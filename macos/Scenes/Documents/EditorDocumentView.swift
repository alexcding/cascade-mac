import AppKit

/// The file itself, with what went wrong over it. Its Save and status sit in the row above it (`FileBrowserController`).
final class EditorPane: NSView {
    private let model: EditorDocumentViewModel
    private let problem = NSTextField.note(font: .preferredFont(forTextStyle: .callout), color: .systemOrange)
    private lazy var retry = PressButton(String(localized: "Retry")) { [model] in model.retry() }
    private let rule = PaintedView(.separatorColor)
    private weak var editor: NSView?
    /// The change whose mark was clicked, and its card.
    private var card: (change: EditorChange, view: ChangeCard)?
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
        showCard(model.askedChange)
        needsLayout = true
    }
    private func showCard(_ change: EditorChange?) {
        guard card?.change != change else { return }
        card?.view.removeFromSuperview()
        card = change.map { change in
            let view = ChangeCard(change: change, close: { [model] in model.dismissChange() }, discard: { [model] in model.revert(change) })
            addSubview(view)
            return (change, view)
        }
    }
    override func viewDidHide() { super.viewDidHide(); model.dismissChange() }
    override func cancelOperation(_ sender: Any?) {
        if card == nil { nextResponder?.tryToPerform(#selector(cancelOperation(_:)), with: sender) } else { model.dismissChange() }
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
        // Under the change's last line, or over its first where there is no room under it.
        if let (change, view) = card, let place = change.place, place.count == 3 {
            let size = view.fittingSize, width = min(size.width, bounds.width - 16)
            let foot = editor.frame.minY + place[1], head = foot - place[2] * Double(max(change.count, 1))
            let y = foot + 4 + size.height <= bounds.height ? foot + 4 : max(editor.frame.minY, head - 4 - size.height)
            view.frame = NSRect(x: max(8, min(place[0] - 4, bounds.width - width - 8)), y: y, width: width, height: size.height)
        }
    }

    isolated deinit { observing?.end() }
}

/// What a change in the gutter was, with Close and Discard Change, as a Git client's editor shows it.
private final class ChangeCard: NSView {
    /// More of what was taken out than this is cut short.
    private static let most = 12

    init(change: EditorChange, close: @escaping () -> Void, discard: @escaping () -> Void) {
        super.init(frame: .zero)
        let sheet = RaisedSheet(radius: 10)
        sheet.fill(self)
        let line = change.start + 1, last = change.start + change.count
        let title = switch change.kind {
        case "added": change.count == 1 ? String(localized: "Added line \(line)") : String(localized: "Added lines \(line)–\(last)")
        case "removed": change.old.count == 1 ? String(localized: "Removed 1 line") : String(localized: "Removed \(change.old.count) lines")
        default: change.count == 1 ? String(localized: "Changed line \(line)") : String(localized: "Changed lines \(line)–\(last)")
        }
        let head = NSTextField.line(title, font: .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold))
        let place = NSTextField.line(String(localized: "Change \(change.index + 1) of \(change.of)"), font: .systemFont(ofSize: NSFont.smallSystemFontSize),
                                     color: Theme.palette.textSecondary.nsColor)
        let top = NSStackView(views: [head, NSView(), place])
        top.orientation = .horizontal
        var parts: [NSView] = [top]
        if !change.old.isEmpty {
            var shown = change.old.prefix(Self.most).joined(separator: "\n")
            if change.old.count > Self.most { shown += "\n" + String(localized: "… \(change.old.count - Self.most) more lines") }
            let was = NSTextField.note(shown, font: .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular), selectable: true)
            was.lineBreakMode = .byTruncatingTail
            was.maximumNumberOfLines = Self.most + 1
            let plate = PaintedView(Theme.palette.dangerBackground.nsColor)
            plate.addSubview(was)
            was.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                was.leadingAnchor.constraint(equalTo: plate.leadingAnchor, constant: 8), was.trailingAnchor.constraint(equalTo: plate.trailingAnchor, constant: -8),
                was.topAnchor.constraint(equalTo: plate.topAnchor, constant: 6), was.bottomAnchor.constraint(equalTo: plate.bottomAnchor, constant: -6),
            ])
            parts.append(plate)
        }
        let closing = PressButton(String(localized: "Close"), press: close)
        let discarding = PressButton(String(localized: "Discard Change"), press: discard)
        discarding.attributedTitle = NSAttributedString(string: discarding.title, attributes: [
            .foregroundColor: Theme.palette.danger.nsColor, .font: discarding.font ?? .systemFont(ofSize: NSFont.systemFontSize),
        ])
        discarding.setAccessibilityHelp(String(localized: "Puts these lines back as committed, in the editor. Undo takes it back."))
        let buttons = NSStackView(views: [NSView(), closing, discarding])
        buttons.orientation = .horizontal
        parts.append(buttons)
        let stack = NSStackView(views: parts)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
        addSubview(stack)
        stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            widthAnchor.constraint(lessThanOrEqualToConstant: 460), widthAnchor.constraint(greaterThanOrEqualToConstant: 300),
        ])
        for part in parts { part.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24).isActive = true }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(title)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isFlipped: Bool { true }
}
