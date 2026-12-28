import AppKit

/// Test the open draft against a real PR or ticket: what matched, what stopped it, and the
/// exact commands a live run would send.
final class AutomationDryRunController: NSViewController {
    private let model: AutomationViewModel
    private let close: () -> Void
    private let results = ColumnPage(spacing: 10, insets: NSEdgeInsets(top: 18, left: 18, bottom: 18, right: 18))
    private var shown: (trace: AutomationTrace?, running: Bool, error: String?)?
    private var observing: Observing?

    init(model: AutomationViewModel, close: @escaping () -> Void) {
        self.model = model
        self.close = close
        super.init(nibName: nil, bundle: nil)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    isolated deinit { observing?.end() }

    override func loadView() {
        let model = model, column = ColumnStack(insets: NSEdgeInsets(top: 24, left: 24, bottom: 24, right: 24)), ticket = model.sampleKind == "jira"
        column.distribution = .fill
        column.add(NSTextField.note(String(localized: "Dry Run"), font: .dialogTitle), after: 4)
        column.add(NSTextField.note(String(localized: "Plans every step against a sample. Lookups run; nothing is written."), color: Theme.palette.ink3.nsColor), after: 18)

        let kind = ticket ? String(localized: "Ticket") : String(localized: "Pull request")
        // By id: a sample kept across a reload may carry an older title than the listed one.
        let sample = FaceChoice<String>(kind, identifier: "automation-sample") { id in model.sample = model.samples.first { $0.id == id } }
        sample.widthAnchor.constraint(equalToConstant: 440).isActive = true
        let refresh = OutlineButton.refresh(String(localized: "samples"), id: "automation-samples") { model.loadSamples() }
        column.add(NSStackView.bar([NSTextField.line(kind, color: Theme.palette.ink2.nsColor), sample, refresh], spacing: 10))
        let types = model.draft?.trigger.types ?? []
        let event = FaceChoice<String>(String(localized: "As if")) { model.sampleEvent = $0 }
        if types.count > 1 {
            event.widthAnchor.constraint(equalToConstant: 320).isActive = true
            column.setCustomSpacing(10, after: column.arrangedSubviews.last!)
            column.add(NSStackView.bar([NSTextField.line(String(localized: "As if"), color: Theme.palette.ink2.nsColor), event], spacing: 10))
        }
        let failure = NSTextField.note(color: Theme.palette.warn.nsColor, selectable: true)
        column.setCustomSpacing(10, after: column.arrangedSubviews.last!)
        column.add(failure, after: 8)

        let frame = PaintedView()
        frame.radius = 16
        frame.border = Theme.palette.hairline.nsColor
        frame.layer?.masksToBounds = true
        results.fill(frame)
        frame.setContentHuggingPriority(.init(1), for: .vertical)
        frame.heightAnchor.constraint(greaterThanOrEqualToConstant: 240).isActive = true
        column.add(frame, after: 18)

        let real = PressButton(String(localized: "Run for Real…")) { [weak self] in
            guard let self else { return }
            NSAlert.ask(String(localized: "Run this automation for real?"),
                        String(localized: "Its actions act on \(model.sample?.label ?? String(localized: "the sample")) as you, even while it is off."),
                        confirm: String(localized: "Run Now"), over: view) { Task { await model.runNow() } }
        }
        let leave = PressButton(String(localized: "Close")) { [close] in model.clearTrace(); close() }
        let go = PressButton(String(localized: "Dry Run")) { Task { await model.dryRun() } }
        leave.keyEquivalent = "\u{1b}"
        go.keyEquivalent = "\r"
        go.setAccessibilityIdentifier("automation-dry-run-go")
        for button in [real, leave, go] { button.controlSize = .large }
        column.add(NSStackView.bar([real], [leave, go]))
        NSLayoutConstraint.activate([column.widthAnchor.constraint(equalToConstant: 660), column.heightAnchor.constraint(equalToConstant: 580)])
        view = column

        observing = Observing { [weak self] in
            sample.show(model.samples.map { sample in (sample.id, sample.detail.map { "\(sample.label) — \($0)" } ?? sample.label) }, selection: model.sample?.id,
                        placeholder: model.samples.isEmpty ? (model.samplesLoading ? String(localized: "Loading…") : String(localized: "None synced"))
                            : ticket ? String(localized: "Choose a ticket") : String(localized: "Choose a pull request"))
            refresh.busy = model.samplesLoading
            event.show(types.map { ($0, model.catalog?.trigger($0)?.localizedLabel ?? $0) }, selection: model.sampleEvent ?? types.first ?? "")
            failure.stringValue = model.samplesError ?? ""
            failure.isHidden = model.samplesError == nil
            let unsaved = model.dirty || model.isNew
            real.isEnabled = model.sample != nil && !unsaved && !model.dryRunning
            real.toolTip = unsaved ? String(localized: "Save first to run for real.") : String(localized: "Execute the actions on this sample now.")
            go.isEnabled = model.sample != nil && !model.dryRunning
            self?.tell()
        }
    }

    private func tell() {
        let next = (trace: model.trace, running: model.dryRunning, error: model.dryRunError)
        if let shown, shown.trace == next.trace, shown.running == next.running, shown.error == next.error { return }
        shown = next
        let column = results.content
        column.removeAll()
        if next.running {
            let spinner = NSProgressIndicator.small()
            spinner.turn(true)
            column.add(spinner).heightAnchor.constraint(equalToConstant: 80).isActive = true
        }
        if let error = next.error { column.add(NSTextField.note(error, color: Theme.palette.warn.nsColor, selectable: true)) }
        if let trace = next.trace {
            column.add(AutomationTraceSteps(trace, inDialog: true))
        } else if !next.running, next.error == nil {
            let hint = NSTextField.note(String(localized: "Choose a sample and run."), color: Theme.palette.ink3.nsColor), place = ColumnStack(insets: NSEdgeInsets(top: 40, left: 0, bottom: 40, right: 0))
            hint.alignment = .center
            place.add(hint)
            column.add(place)
        }
    }
}

/// A trace, step by step: the trigger, then each filter and action with its outcome and commands.
final class AutomationTraceSteps: ColumnStack {
    /// In Dry Run the text is the dialog's one size; in the page's list of runs, the list's own.
    private let inDialog: Bool
    private func font(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont { .systemFont(ofSize: inDialog ? NSFont.systemFontSize : size, weight: weight) }

    init(_ trace: AutomationTrace, inDialog: Bool = false) {
        self.inDialog = inDialog
        super.init(spacing: 14)
        let palette = Theme.palette
        row(symbol: trace.triggerMatched ? "bolt.fill" : "bolt.slash", tint: trace.triggerMatched ? palette.accent.nsColor : palette.warn.nsColor,
            title: trace.triggerMatched ? String(localized: "Trigger matches") : String(localized: "Trigger would not fire"), detail: trace.triggerDetail)
        for step in trace.steps {
            row(symbol: AutomationStatus.symbol(step.status), tint: AutomationStatus.tint(step.status), title: AutomationCatalogText.localized(step.label),
                status: AutomationStatus.title(step.status), detail: step.detail, commands: step.commands)
        }
        if trace.status == "limited" {
            row(symbol: "hourglass", tint: palette.warn.nsColor, title: "", detail: String(localized: "Held back: this automation already ran 30 times in the last hour."))
        }
    }

    private func row(symbol: String, tint: NSColor, title: String, status: String? = nil, detail: String, commands: [String] = []) {
        let icon = NSImageView(), words = ColumnStack(spacing: 5), row = NSStackView(views: [icon, words])
        icon.image = .glyph(symbol, size: 12, weight: .semibold)
        icon.contentTintColor = tint
        icon.setAccessibilityElement(false)
        NSLayoutConstraint.activate([icon.widthAnchor.constraint(equalToConstant: 16), icon.heightAnchor.constraint(equalToConstant: 16)])
        if !title.isEmpty {
            let head = NSTextField.note(selectable: true), text = NSMutableAttributedString(string: title, attributes: [.font: font(13.5, .semibold), .foregroundColor: NSColor.labelColor])
            if let status { text.append(NSAttributedString(string: "  \(status)", attributes: [.font: font(12, inDialog ? .regular : .medium), .foregroundColor: tint])) }
            head.allowsEditingTextAttributes = true
            head.attributedStringValue = text
            words.add(head)
        }
        if !detail.isEmpty { words.add(NSTextField.note(detail, font: font(12.5), color: title.isEmpty ? tint : Theme.palette.ink2.nsColor, selectable: true)) }
        for command in commands {
            let box = PaintedView(Theme.palette.surfaceHover.nsColor)
            box.radius = 6
            NSTextField.note(command, font: inDialog ? .dialogCode : .monospacedSystemFont(ofSize: 11.5, weight: .regular), selectable: true)
                .pin(to: box, insets: NSEdgeInsets(top: 5, left: 6, bottom: 5, right: 6))
            words.add(box)
        }
        row.give(words)
        row.alignment = .top
        row.spacing = 10
        add(row)
    }
}

/// Recorded automatic and manual runs of the open pipeline, as a ruled list; a row opens to
/// its trace.
final class AutomationRunsView: ColumnStack {
    private let model: AutomationViewModel
    private lazy var refresh = OutlineButton.refresh(String(localized: "Runs"), id: "automation-runs") { [model] in model.loadRuns() }
    private lazy var header = SectionHeader(String(localized: "Runs"), trailing: refresh)
    private let hint = NSTextField.note(String(localized: "No runs yet. They appear here once the automation is on and an event matches its trigger, or after Run for Real."),
                                        font: .systemFont(ofSize: 12), color: Theme.palette.ink3.nsColor)
    private let list = ColumnStack()
    private var runs: [AutomationTrace] = []
    private var expanded: Set<String> = []
    private var observing: Observing?

    init(model: AutomationViewModel) {
        self.model = model
        super.init(spacing: 14)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityIdentifier("automation-runs")
        add(header)
        add(hint)
        add(list)
        observing = Observing { [weak self] in
            guard let self else { return }
            header.show(detail: model.runs.isEmpty ? String(localized: "Automatic and manual runs") : String(localized: "\(model.runs.count) recorded, newest first"))
            refresh.busy = model.runsLoading
            hint.isHidden = !model.runs.isEmpty || model.runsLoading
            if runs != model.runs { runs = model.runs; show() }
        }
    }
    isolated deinit { observing?.end() }

    private func show() {
        list.removeAll()
        if !runs.isEmpty { list.add(NSView.rule()) }
        for run in runs {
            let open = expanded.contains(run.id)
            list.add(AutomationRunRow(run, open: open) { [weak self] in
                guard let self else { return }
                if open { expanded.remove(run.id) } else { expanded.insert(run.id) }
                show()
            })
            list.add(NSView.rule())
            if open {
                let place = ColumnStack(insets: NSEdgeInsets(top: 16, left: 31, bottom: 16, right: 31))
                place.add(AutomationTraceSteps(run))
                list.add(place)
                list.add(NSView.rule())
            }
        }
    }
}

/// One run: how it ended, on what, and when.
private final class AutomationRunRow: HoverTile {
    private let act: () -> Void
    private let icon = NSImageView(), chevron = NSImageView()
    private let subject: NSTextField, status: NSTextField, time: NSTextField

    init(_ run: AutomationTrace, open: Bool, act: @escaping () -> Void) {
        self.act = act
        let tint = AutomationStatus.tint(run.status)
        subject = .line(run.subject, font: .systemFont(ofSize: 13.5))
        status = .line(AutomationStatus.title(run.status), font: .systemFont(ofSize: 12, weight: .medium), color: tint)
        time = .line(AutomationStatus.relative(run.finishedAt), font: .monospacedDigitSystemFont(ofSize: 12, weight: .regular), color: Theme.palette.ink3.nsColor)
        super.init(radius: 0)
        over = .wash(0.04)
        icon.image = .glyph(AutomationStatus.symbol(run.status), size: 11, weight: .bold)
        icon.contentTintColor = tint
        chevron.image = .glyph(open ? "chevron.down" : "chevron.right", size: 10, weight: .semibold)
        chevron.contentTintColor = Theme.palette.ink3.nsColor
        for part in [icon, subject, status, time, chevron] as [NSView] { part.setAccessibilityElement(false); addSubview(part) }
        describe([run.subject, status.stringValue, time.stringValue].joined(separator: ", "), identifier: "automation-run-\(run.id)")
        cell?.setAccessibilityExpanded(open)
    }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 44) }
    override func layout() {
        super.layout()
        func put(_ label: NSTextField, end: CGFloat, width: CGFloat) {
            let height = ceil(label.fittingSize.height)
            label.frame = NSRect(x: end - width, y: (bounds.height - height) / 2, width: width, height: height)
        }
        icon.frame = NSRect(x: 8, y: 14, width: 16, height: 16)
        chevron.frame = NSRect(x: bounds.width - 22, y: 14, width: 14, height: 16)
        put(time, end: bounds.width - 30, width: ceil(time.fittingSize.width))
        put(status, end: time.frame.minX - 6, width: ceil(status.fittingSize.width))
        let end = status.frame.minX - 6
        put(subject, end: end, width: max(0, end - 29))
    }
    override func press() { act() }
}
