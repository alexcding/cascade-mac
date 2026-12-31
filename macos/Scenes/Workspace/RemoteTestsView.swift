import AppKit

/// The pane's Tests tab: how the tests sent to another Mac are going (`RemoteTestRuns`).
@MainActor final class RemoteTestsView: PaintedView {
    private let model: SessionWorkspaceViewModel
    private let runs: RemoteTestRuns
    private let page = ColumnPage(spacing: 6, insets: NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20))
    private var note: PaneNote?
    private let title = RemoteTestsView.label(15, .semibold), state = RemoteTestsView.label(26, .bold)
    private let detail = RemoteTestsView.label(13), problem = RemoteTestsView.label(13), clock = RemoteTestsView.label(13)
    private let bar = NSProgressIndicator()
    private let list = ColumnStack(spacing: 6)
    private var observing: Observing?
    private var ticking: Timer?
    /// The rows a long run shows, beside its failures.
    static let newest = 60

    init(model: SessionWorkspaceViewModel) {
        self.model = model
        runs = model.remoteTests
        super.init(.windowBackgroundColor)
        page.fill(self)
        clock.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        for label in [detail, clock] { label.textColor = .secondaryLabelColor }
        problem.textColor = Theme.palette.danger.nsColor
        for label in [detail, problem] { label.maximumNumberOfLines = 0; label.lineBreakMode = .byWordWrapping }
        bar.style = .bar
        bar.isIndeterminate = true
        bar.controlSize = .small
        page.content.add(title)
        page.content.add(state)
        page.content.add(clock)
        page.content.add(detail, after: 10)
        page.content.add(bar, after: 10)
        page.content.add(problem, after: 10)
        page.content.add(list)
        observing = Observing { [weak self] in self?.show() }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        ticking?.invalidate()
        ticking = nil
        guard window != nil, let worktree = model.session?.worktree, !worktree.isEmpty else { return runs.rest() }
        runs.follow(worktree: worktree)
        ticking = .scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
    }

    private static func label(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSTextField {
        let label = NSTextField(labelWithString: "")
        label.font = .systemFont(ofSize: size, weight: weight)
        label.lineBreakMode = .byTruncatingMiddle
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.isSelectable = true
        return label
    }

    private func show() {
        page.isHidden = runs.run == nil
        guard let run = runs.run else {
            if note == nil {
                let note = PaneNote(symbol: WorkspaceTool.tests.symbol, title: String(localized: "No remote tests yet"),
                                    hint: String(localized: "Tests sent to \(TestRunnerPreferences.shared.selection) show their progress here."),
                                    step: .init(title: String(localized: "Run Tests"), identifier: "remote-tests-run") { [model] in model.runTests() })
                note.fill(self)
                self.note = note
            }
            return
        }
        note?.removeFromSuperview()
        note = nil
        let running = runs.outcome == .running, passed = run.count("passed"), failed = run.count("failed")
        title.stringValue = String(localized: "\(run.scheme) on \(run.host ?? "")")
        state.stringValue = switch runs.outcome {
        case .running: Self.step(run.phase)
        case .passed: String(localized: "Passed")
        case .failed: String(localized: "Failed")
        case .stopped: String(localized: "Stopped")
        }
        state.textColor = switch runs.outcome {
        case .passed: Theme.palette.success.nsColor
        case .failed: Theme.palette.danger.nsColor
        default: .labelColor
        }
        let counts = run.tests.isEmpty ? nil : String(localized: "\(passed) passed") + " · " + String(localized: "\(failed) failed")
        let now = running ? run.current ?? (run.phase == "Testing" ? nil : run.now) : nil
        detail.stringValue = [counts, now].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: "\n")
        detail.isHidden = detail.stringValue.isEmpty
        bar.isHidden = !running
        if running { bar.startAnimation(nil) } else { bar.stopAnimation(nil) }
        problem.stringValue = run.problem ?? ""
        problem.isHidden = problem.stringValue.isEmpty
        tick()
        // Failures first, then the newest. A run can have thousands, which this is no place to read.
        let failures = run.tests.filter { $0.state == "failed" }.prefix(Self.newest)
        let rest = run.tests.filter { $0.state != "failed" }.suffix(Self.newest).reversed()
        list.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for test in Array(failures) + Array(rest) { list.add(Self.row(test)) }
    }

    /// The tool's own words for a step, in the person's language.
    static func step(_ phase: String) -> String {
        switch phase {
        case "Copying": String(localized: "Sending project…")
        case "Queued": String(localized: "Waiting for another test…")
        case "Waiting": String(localized: "Waiting for the VM…")
        case "Starting VM": String(localized: "Starting VM…")
        case "Building": String(localized: "Building…")
        case "Testing": String(localized: "Testing…")
        default: String(localized: "Running…")
        }
    }

    private func tick() {
        guard let run = runs.run else { return }
        let seconds = Int((run.ended ?? .now).timeIntervalSince(run.started))
        clock.stringValue = Duration.seconds(max(0, seconds)).formatted(.time(pattern: seconds < 3600 ? .minuteSecond : .hourMinuteSecond))
    }

    private static func row(_ test: RemoteTestRun.Test) -> NSView {
        let (symbol, tint): (String, NSColor) = switch test.state {
        case "passed": ("checkmark", Theme.palette.success.nsColor)
        case "failed": ("xmark", Theme.palette.danger.nsColor)
        case "running": ("circle.dotted", Theme.palette.accent.nsColor)
        default: ("minus", .secondaryLabelColor)
        }
        let icon = NSImageView(), name = label(12)
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: test.state)
        icon.contentTintColor = tint
        icon.setContentHuggingPriority(.required, for: .horizontal)
        icon.widthAnchor.constraint(equalToConstant: 16).isActive = true
        name.stringValue = test.name
        name.toolTip = test.name
        let line = NSStackView(views: [icon, name])
        line.spacing = 6
        guard let message = test.message, !message.isEmpty else { return line }
        let words = label(12), column = ColumnStack(spacing: 2)
        words.stringValue = message
        words.maximumNumberOfLines = 0
        words.lineBreakMode = .byWordWrapping
        words.textColor = Theme.palette.danger.nsColor
        column.add(line)
        column.add(words)
        return column
    }

    isolated deinit {
        observing?.end()
        ticking?.invalidate()
        runs.rest()
    }
}
