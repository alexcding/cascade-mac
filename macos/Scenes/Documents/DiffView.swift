import AppKit

/// A diff on screen: its page (`DiffPage`), which the model owns, with what went wrong over it. Discarding a block is asked for in a sheet.
final class DiffPane: NSView {
    private let model: DiffViewModel
    private let host = ChatSurfaceHost()
    private let spinner = NSProgressIndicator()
    private let problem = NSTextField.note(font: .preferredFont(forTextStyle: .callout), color: .systemOrange)
    private lazy var reload = PressButton(String(localized: "Reload Changes")) { [model] in model.reload() }
    private let rule = PaintedView(.separatorColor)
    private let sheet = SheetSlot()
    private var observing: Observing?

    init(model: DiffViewModel) {
        self.model = model
        super.init(frame: .zero)
        spinner.style = .spinning
        spinner.isDisplayedWhenStopped = false
        [host, spinner, problem, reload, rule].forEach(addSubview)
        observing = Observing { [weak self] in self?.update() }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isFlipped: Bool { true }

    private func update() {
        let error = model.error
        problem.stringValue = error ?? ""
        for view in [problem, reload, rule] { view.isHidden = error == nil }
        if host.transcript !== model.page { host.show(model.page) }
        if model.page == nil { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        showDiscard(model.coordinator.discardProposal)
        needsLayout = true
    }

    private func showDiscard(_ proposal: DiscardProposal?) {
        sheet.show(proposal?.id, over: self) {
            proposal.flatMap { proposal in model.actions.map { DiscardChangeController(model: $0, proposal: proposal) } }
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { showDiscard(nil) } else { update() }
    }

    override func layout() {
        super.layout()
        var top: CGFloat = 0
        if !problem.isHidden {
            let button = reload.fittingSize
            let width = max(40, bounds.width - 30 - button.width)
            problem.preferredMaxLayoutWidth = width
            let tall = max(ceil(problem.fittingSize.height), button.height)
            problem.frame = NSRect(x: 10, y: 10, width: width, height: tall)
            reload.frame = NSRect(x: bounds.width - 10 - button.width, y: 10 + (tall - button.height) / 2, width: button.width, height: button.height)
            rule.frame = NSRect(x: 0, y: tall + 20, width: bounds.width, height: Theme.Size.hairline)
            top = rule.frame.maxY
        }
        host.frame = NSRect(x: 0, y: top, width: bounds.width, height: max(0, bounds.height - top))
        spinner.frame = NSRect(x: bounds.midX - 16, y: top + host.frame.height / 2 - 16, width: 32, height: 32)
    }

    isolated deinit { observing?.end(); host.show(nil) }
}
