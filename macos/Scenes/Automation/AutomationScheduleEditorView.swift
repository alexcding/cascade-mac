import AppKit

/// A scheduled automation as a page: its name and the prompt the agent starts with on the left,
/// and on the right where the agent works and when, in a column of its own. Runs, saving and
/// Run Now sit in the bar along the bottom, as the pipeline editor's do.
final class AutomationScheduleEditorView: AutomationPage {
    override var parting: String { String(localized: "Existing Activity entries are kept. Sessions its runs started stay.") }
    private let place = NSView()
    // No rule beside the column: the toolbar draws none over it, so one would start
    // from nowhere. Its own fill sets it apart.
    private let settings = PaintedView(.wash(0.015))
    private let prompt: PlainTextBox
    private let advice = NSTextField.note(font: .systemFont(ofSize: 11.5), color: Theme.palette.ink3.nsColor)
    private lazy var writing = write()
    private lazy var stop = PressButton(String(localized: "Stop Run")) { [model] in Task { await model.stopRun() } }
    private lazy var run = PressButton(String(localized: "Run Now")) { [model] in Task { await model.runScheduled() } }
    private var panel: AutomationViewModel.Panel?
    private var observing: Observing?

    init(model: AutomationViewModel) {
        prompt = .faced(String(localized: "Run the weekly dependency audit and summarize risky changes."), label: String(localized: "Prompt"), code: 13, lines: 3 ... 10,
                        identifier: "automation-prompt") { model.draft?.schedule.prompt = $0 }
        super.init(model: model, editor: String(localized: "Schedule"))
        prompt.fills = true
        prompt.radius = 10
        prompt.border = Theme.palette.hairline.nsColor
        stop.hasDestructiveAction = true
        stop.toolTip = String(localized: "Stop the current run and keep the schedule unchanged.")
        stop.setAccessibilityIdentifier("automation-stop-run")
        run.setAccessibilityIdentifier("automation-run-now")
        live.toolTip = String(localized: "On: starts the agent at the scheduled times while Cascade is open.")
        let header = NSStackView(views: [name, mode, live]), panels = NSStackView.bar(tabs), left = ColumnStack(insets: NSEdgeInsets(top: 24, left: 28, bottom: 16, right: 28))
        header.give(name)
        header.spacing = 12
        header.setCustomSpacing(24, after: name)
        left.distribution = .fill
        left.add(header, after: 16)
        left.add(panels, after: 20)
        left.add(place)
        place.setContentHuggingPriority(.init(1), for: .vertical)
        ColumnPage(insets: NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)).fill(settings)
        (settings.subviews.first as? ColumnPage)?.content.add(AutomationScheduleSettings(model: model))
        settings.widthAnchor.constraint(equalToConstant: 320).isActive = true
        let body = NSStackView(views: [left, settings])
        body.spacing = 0
        body.alignment = .top
        body.detachesHiddenViews = true
        for view in [left, settings] { view.heightAnchor.constraint(equalTo: body.heightAnchor).isActive = true }
        body.give(left)
        stand(body, over: foot([stop, run]))
        observing = Observing { [weak self] in
            self?.update()
            panels.isHidden = model.isNew
        }
    }
    isolated deinit { observing?.end() }

    private func write() -> NSView {
        let column = ColumnStack(spacing: 8)
        column.distribution = .fill
        column.add(AutomationSectionLabel(String(localized: "Prompt")))
        column.add(prompt)
        column.add(advice)
        prompt.setContentHuggingPriority(.init(1), for: .vertical)
        return column
    }

    private func update() {
        guard let draft = model.draft else { return }
        showCommon()
        if panel != model.panel {
            panel = model.panel
            place.subviews.forEach { $0.removeFromSuperview() }
            if panel == .runs {
                let page = ColumnPage(insets: NSEdgeInsets())
                page.content.add(AutomationRunsView(model: model))
                page.fill(place)
            } else {
                writing.pin(to: place)
            }
            settings.isHidden = panel != .editor
        }
        prompt.text = draft.schedule.prompt
        advice.stringValue = draft.isProjectRun ? String(localized: "Describe the change and how to verify it. Follow progress in Runs.")
            : String(localized: "The agent receives this prompt in the terminal. You can include skills, file paths and slash commands.")
        stop.isHidden = model.isNew || model.activeWorker == nil
        stop.isEnabled = !model.dryRunning
        run.isHidden = model.isNew || model.activeWorker != nil
        run.isEnabled = !model.dirty && !model.dryRunning && !model.saving
        run.toolTip = model.dirty ? String(localized: "Save before running.") : String(localized: "Start a run now, outside the schedule.")
        spinner.turn(model.saving || model.dryRunning)
        save.title = model.isNew ? String(localized: "Create") : String(localized: "Save")
        tell(draft)
    }
    private func tell(_ draft: Automation) {
        status.toolTip = nil
        if let error = model.error ?? model.dryRunError {
            status.tell("exclamationmark.triangle.fill", error, Theme.palette.warn.nsColor)
        } else if draft.schedule.needsTestCommand {
            status.tell("checklist", String(localized: "Enter a test command to save."), Theme.palette.ink3.nsColor)
        } else if let trace = model.activeWorker ?? model.trace {
            status.tell(AutomationStatus.symbol(trace.status), trace.status == "completed" && !draft.isProjectRun ? String(localized: "Agent started") : AutomationStatus.title(trace.status),
                        AutomationStatus.tint(trace.status))
            status.toolTip = trace.steps.map { "\($0.label): \($0.detail)" }.joined(separator: "\n")
        } else {
            showSaved(new: ("clock", String(localized: "Once on, runs at its times while Cascade is open.")))
        }
    }
}

/// The right-hand column: the agent, the project, where it works, and when. Made again when a choice brings other fields.
private final class AutomationScheduleSettings: ColumnStack {
    private struct Shape: Equatable { let tests: Bool, workspace: Automation.Schedule.Workspace, cadence: Automation.Schedule.Repeat }
    private let model: AutomationViewModel
    private var shape: Shape?
    private var live: [(Automation.Schedule) -> Void] = []
    private var observing: Observing?

    init(model: AutomationViewModel) {
        self.model = model
        super.init(spacing: 20)
        observing = Observing { [weak self] in self?.update() }
    }
    isolated deinit { observing?.end() }

    private func update() {
        guard let schedule = model.draft?.schedule else { return }
        let next = Shape(tests: schedule.runsTests, workspace: schedule.workspace, cadence: schedule.repeat)
        if next != shape {
            shape = next
            live = []
            removeAll()
            build(next)
        }
        live.forEach { $0(schedule) }
    }

    private func build(_ shape: Shape) {
        let model = model
        section(String(localized: "Agent")) { column in
            choice(String(localized: "Agent"), \.cli, in: column) { _ in SessionAgent.allCases.filter { $0.driver != nil }.map { ($0.rawValue, $0.label) } }
        }
        section(String(localized: "Project")) { column in
            choice(String(localized: "Project"), \.project, in: column, placeholder: String(localized: "Choose a project")) { _ in model.projects.map { ($0.id, $0.name) } }
        }
        if shape.tests {
            section(String(localized: "Test command")) { column in
                field("cargo test", String(localized: "Test command"), \.testCommand, code: 12, identifier: "automation-test-command", in: column)
                note(String(localized: "Enter a Cargo, Swift Testing or XCTest command. Cascade runs it in a new worktree after each turn. The agent can try up to two repairs."), 11.5, in: column)
                note(String(localized: "Use trusted projects and commands only. Permission requests stop the run."), 11.5, in: column)
            }
        } else {
            section(String(localized: "Workspace"),
                    help: String(localized: "New run: a new branch and worktree for every run. Worktree: every run works in the worktree of the branch you name.")) { column in
                segments([(.new, String(localized: "New run")), (.worktree, String(localized: "Worktree"))], \.workspace, identifier: "automation-workspace", in: column)
                if shape.workspace == .worktree { field("main", String(localized: "Branch"), \.branch, identifier: "automation-branch", in: column) }
            }
            section(String(localized: "Session"),
                    help: String(localized: "Fresh: each run starts a new conversation. Reuse: each run continues the last run’s session and conversation.")) { column in
                segments([(.fresh, String(localized: "Fresh")), (.reuse, String(localized: "Reuse"))], \.session, identifier: "automation-session", in: column)
            }
        }
        section(String(localized: "Schedule")) { column in
            choice(String(localized: "Schedule"), \.repeat, identifier: "automation-repeat", in: column) { _ in
                Automation.Schedule.Repeat.allCases.map { ($0, Automation.Schedule.label($0)) }
            }
            times(shape.cadence, in: column)
        }
        section(String(localized: "Grace"),
                help: String(localized: "A run missed while the Mac slept or Cascade was closed still starts if it is no later than this. Only the latest missed run starts.")) { column in
            choice(String(localized: "Grace"), \.graceMinutes, in: column) { schedule in
                Self.offered(Automation.Schedule.graceChoices.map { ($0.minutes, $0.label) }, keeping: (schedule.graceMinutes, String(localized: "\(schedule.graceMinutes) minutes")))
            }
        }
        precheck()
    }

    // MARK: Fields

    private func section(_ title: String, help: String? = nil, _ fill: (ColumnStack) -> Void) {
        let column = ColumnStack(spacing: 8)
        column.add(AutomationSectionLabel(title, help: help), wide: false)
        fill(column)
        add(column)
    }
    private func note(_ text: String, _ size: CGFloat, in column: ColumnStack) {
        column.add(NSTextField.note(text, font: .systemFont(ofSize: size), color: Theme.palette.ink3.nsColor))
    }
    private func picker<Value: Hashable>(_ title: String, _ path: WritableKeyPath<Automation.Schedule, Value>, identifier: String? = nil, placeholder: String = "",
                                         options: @escaping (Automation.Schedule) -> [FaceChoice<Value>.Option]) -> FaceChoice<Value> {
        let face = FaceChoice<Value>(title, identifier: identifier) { [model] in model.draft?.schedule[keyPath: path] = $0 }
        live.append { face.show(options($0), selection: $0[keyPath: path], placeholder: placeholder) }
        return face
    }
    private func choice<Value: Hashable>(_ title: String, _ path: WritableKeyPath<Automation.Schedule, Value>, identifier: String? = nil, in column: ColumnStack,
                                         placeholder: String = "", options: @escaping (Automation.Schedule) -> [FaceChoice<Value>.Option]) {
        column.add(picker(title, path, identifier: identifier, placeholder: placeholder, options: options))
    }
    private func field(_ placeholder: String, _ label: String, _ path: WritableKeyPath<Automation.Schedule, String>, code: CGFloat? = nil, identifier: String, in column: ColumnStack) {
        let box = column.add(FaceField(placeholder, label: label, code: code, identifier: identifier) { [model] in model.draft?.schedule[keyPath: path] = $0 })
        live.append { box.field.text = $0[keyPath: path] }
    }
    /// A few exclusive choices side by side, as the Tickets tab's filter chips. Named by the value, not its words, so the name holds in
    /// every language.
    private func segments<Value: Hashable>(_ options: [(Value, String)], _ path: WritableKeyPath<Automation.Schedule, Value>, identifier: String, in column: ColumnStack) {
        let chips = options.map { value, title in
            (value, title, ChipButton(title, identifier: "\(identifier)-\(String(describing: value))") { [model] in model.draft?.schedule[keyPath: path] = value })
        }
        column.add(NSStackView.bar(chips.map(\.2), spacing: 4))
        live.append { schedule in for (value, title, chip) in chips { chip.show(title, count: nil, active: schedule[keyPath: path] == value) } }
    }
    /// The choices, and the schedule's own when it is none of them.
    private static func offered(_ choices: [FaceChoice<Int>.Option], keeping own: FaceChoice<Int>.Option) -> [FaceChoice<Int>.Option] {
        choices.contains { $0.value == own.value } ? choices : [own] + choices
    }

    private func times(_ cadence: Automation.Schedule.Repeat, in column: ColumnStack) {
        if cadence == .cron {
            field("0 9 * * 1-5", String(localized: "Cron"), \.cron, code: 12.5, identifier: "automation-cron", in: column)
            return note(String(localized: "Minute, hour, day, month, weekday, in local time."), 11, in: column)
        }
        if cadence == .weekly { column.add(weekdays()) }
        if cadence == .hours {
            choice(String(localized: "Every"), \.everyHours, identifier: "automation-every-hours", in: column) { schedule in
                let label = { (hours: Int) in hours == 1 ? String(localized: "Every hour") : String(localized: "Every \(hours) hours") }
                return Self.offered((1 ... 24).map { ($0, label($0)) }, keeping: (schedule.everyHours, label(schedule.everyHours)))
            }
        }
        let hour = picker(String(localized: "Hour"), \.hour, identifier: "automation-time") { _ in Self.hours }
        let minute = picker(String(localized: "Minute"), \.minute, identifier: "automation-minute") { _ in (0 ..< 60).map { ($0, String(format: "%02d", $0)) } }
        hour.widthAnchor.constraint(equalToConstant: 92).isActive = true
        minute.widthAnchor.constraint(equalToConstant: 64).isActive = true
        column.add(NSStackView.bar([NSTextField.line(cadence == .hours ? String(localized: "Starting at") : String(localized: "Time"),
                                                     font: .systemFont(ofSize: 12), color: Theme.palette.ink2.nsColor)], [hour, minute], spacing: 4))
    }
    /// Every hour of the day, as the user's clock writes it (9 AM, or 09): each formatted on a
    /// fixed day in GMT, which no daylight-saving change skips, and again whenever it is drawn, so a
    /// change of locale or of 12- or 24-hour time shows.
    private static var hours: [FaceChoice<Int>.Option] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let style = Date.FormatStyle(timeZone: .gmt).hour()
        return (0 ..< 24).map { hour in
            (hour, (calendar.date(from: DateComponents(year: 2001, month: 1, day: 1, hour: hour)) ?? Date()).formatted(style))
        }
    }
    /// The days a weekly schedule runs on, Monday first, as toggles.
    private func weekdays() -> NSView {
        let short = Calendar.current.veryShortWeekdaySymbols, long = Calendar.current.weekdaySymbols
        let days = (1 ... 7).map { day in
            (day, FilledTag(short[day % 7], said: long[day % 7], height: 26, padding: 4, radius: 6, font: .systemFont(ofSize: 12, weight: .medium), idle: Theme.palette.hairline.nsColor) { [model] in
                guard let picked = model.draft?.schedule.days else { return }
                model.draft?.schedule.days = picked.contains(day) ? picked.filter { $0 != day } : (picked + [day]).sorted()
            })
        }
        let row = NSStackView(views: days.map(\.1))
        row.distribution = .fillEqually
        row.spacing = 4
        live.append { schedule in for (day, tag) in days { tag.active = schedule.days.contains(day) } }
        return row
    }

    private func precheck() {
        let column = ColumnStack(spacing: 8), timeout = picker(String(localized: "Timeout"), \.precheckTimeout) { schedule in
            Self.offered(Automation.Schedule.timeoutChoices.map { ($0.seconds, $0.label) }, keeping: (schedule.precheckTimeout, String(localized: "\(schedule.precheckTimeout) sec")))
        }
        timeout.widthAnchor.constraint(equalToConstant: 110).isActive = true
        column.add(NSStackView.bar([AutomationSectionLabel(String(localized: "Precheck"), help: String(localized: "A zsh script run in the project folder before each run. A non-zero exit skips the run; what it prints is added under the prompt."))],
                                   [AutomationSectionLabel(String(localized: "Timeout")), timeout]))
        let box = column.add(PlainTextBox.faced("gh pr list --json number -q '.[0].number'", label: String(localized: "Precheck"), code: 12, lines: 3 ... 5, identifier: "automation-precheck") {
            [model] in model.draft?.schedule.precheck = $0
        })
        box.border = Theme.palette.hairline.nsColor
        live.append { box.text = $0.precheck }
        add(column)
    }
}
