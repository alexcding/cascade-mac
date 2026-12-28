import AppKit

/// Asks before a block of changes is rewritten on disk, showing it.
final class DiscardChangeController: NSViewController {
    private let model: GitChangesActions
    private let proposal: DiscardProposal
    private var observing: Observing?

    init(model: GitChangesActions, proposal: DiscardProposal) {
        self.model = model
        self.proposal = proposal
        super.init(nibName: nil, bundle: nil)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        let form = FormStack(width: 620, inset: 24, spacing: 14)
        form.add(NSTextField.note(String(localized: "Discard this change block?"), font: .boldSystemFont(ofSize: NSFont.systemFontSize)))
        form.add(NSTextField.note(proposal.path, font: .systemFont(ofSize: NSFont.systemFontSize, weight: .medium), selectable: true))
        form.add(NSTextField.note(String(localized: "This rewrites the selected block on disk and cannot be undone. Other change blocks remain.")))

        let scroll = NSTextView.scrollableTextView()
        if let text = scroll.documentView as? NSTextView {
            text.string = proposal.patch
            text.isEditable = false
            text.drawsBackground = false
            text.font = .monospacedSystemFont(ofSize: 10, weight: .regular)
            text.textColor = .labelColor
            text.textContainerInset = NSSize(width: 5, height: 10)
            // A long line is scrolled to, never wrapped.
            text.isHorizontallyResizable = true
            text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
            text.textContainer?.widthTracksTextView = false
            text.textContainer?.size = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        }
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        let face = PaintedView(.quaternarySystemFill)
        face.radius = 6
        scroll.fill(face)
        face.heightAnchor.constraint(equalToConstant: 240).isActive = true
        form.add(face)

        let problem = form.add(NSTextField.note(color: .systemOrange, selectable: true))
        let cancel = PressButton(String(localized: "Cancel")) { [model] in model.cancelDiscard() }
        cancel.keyEquivalent = "\u{1b}"
        let spinner = NSProgressIndicator.small()
        let discard = PressButton(String(localized: "Discard Block")) { [model] in Task { await model.confirmDiscard() } }
        discard.hasDestructiveAction = true
        form.row([cancel], [spinner, discard])
        view = form
        observing = Observing { [model] in
            problem.stringValue = model.error ?? ""
            problem.isHidden = model.error == nil
            spinner.turn(model.busy)
            cancel.isEnabled = !model.busy
            discard.isEnabled = !model.busy
        }
    }

    isolated deinit { observing?.end() }
}
