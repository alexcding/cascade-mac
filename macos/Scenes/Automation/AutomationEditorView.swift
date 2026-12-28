import AppKit

/// One pipeline as a page in the Dashboard's style: the name as the page title with its mode
/// beside it, then When → Only if → Then as outlined cards joined by a rule, and a bar that
/// saves, reverts and dry-runs.
final class AutomationEditorView: AutomationPage {
    private enum Part: Equatable { case waiting, editor, runs }
    // The page inset lives inside the scroll view, so its scroller runs down the pane's edge.
    private let page = ColumnPage(insets: NSEdgeInsets(top: 28, left: 28, bottom: 40, right: 28), widest: Theme.Size.readableColumn)
    private let caption = NSTextField.line(font: .systemFont(ofSize: 13, weight: .medium), color: Theme.palette.ink3.nsColor)
    private let place = ColumnStack()
    private lazy var dryRun = PressButton(String(localized: "Dry Run…")) { [weak self] in self?.testing = true; self?.model.loadSamples(); self?.showSheet() }
    private lazy var bar = foot([dryRun])
    private let slot = SheetSlot()
    private var testing = false
    private var part: Part?
    private var observing: Observing?

    init(model: AutomationViewModel) {
        super.init(model: model, editor: AutomationViewModel.Panel.editor.label)
        // The Dashboard's page header, with the name editable in the title's place.
        let titles = ColumnStack(spacing: 4), switches = NSStackView(views: [mode, live]), header = NSStackView(views: [titles, switches]), panels = NSStackView.bar(tabs)
        titles.add(caption)
        titles.add(name)
        header.give(titles)
        switches.edgeInsets.bottom = 6
        switches.toolTip = String(localized: "On: runs and acts on real events. Try it with Dry Run first.")
        header.alignment = .bottom
        header.spacing = 24
        page.content.add(header, after: 20)
        page.content.add(panels, after: 32)
        page.content.add(place)
        dryRun.setAccessibilityIdentifier("automation-dry-run")
        stand(page, over: bar)
        observing = Observing { [weak self] in
            self?.update()
            panels.isHidden = model.isNew
        }
    }
    isolated deinit { observing?.end() }

    private func update() {
        guard model.draft != nil else { return }
        showCommon()
        caption.stringValue = said
        let next: Part = model.panel == .runs ? .runs : model.catalog == nil ? .waiting : .editor
        if part != next {
            part = next
            place.removeAll()
            switch next {
            case .editor: place.add(AutomationChain(model: model))
            case .runs: place.add(AutomationRunsView(model: model))
            case .waiting:
                let spinner = NSProgressIndicator.small()
                spinner.turn(true)
                place.add(spinner, wide: false)
            }
        }
        bar.isHidden = next == .runs
        dryRun.isEnabled = model.draft?.trigger.types.isEmpty == false
        spinner.turn(model.saving)
        if let error = model.error { status.tell("exclamationmark.triangle.fill", error, Theme.palette.warn.nsColor) } else {
            showSaved(new: (nil, String(localized: "Not saved yet")))
        }
    }
    private var said: String {
        guard let draft = model.draft else { return "" }
        if model.isNew { return String(localized: "New automation · not saved") }
        let mode = draft.mode == .live ? String(localized: "On — acts on real events") : String(localized: "Off — automatic runs disabled")
        return model.automations.first { $0.id == draft.id }?.lastRun.map { "\(mode) · \(AutomationStatus.lastRun($0))" } ?? mode
    }
    private func showSheet() {
        slot.show(testing ? AnyHashable("dry-run") : nil, over: self) {
            AutomationDryRunController(model: model) { [weak self] in self?.testing = false; self?.showSheet() }
        }
    }
}

/// When, only if and then: a card for each trigger, filter and action, the parts joined by a rule. Made again when a part comes, goes or
/// moves; what is typed in one only changes that one.
private final class AutomationChain: ColumnStack {
    private struct Step: Equatable { let id: String, type: String, params: [String], first: Bool, last: Bool }
    private struct Shape: Equatable { let triggers: [String], params: [String], projects: [AutomationViewModel.ProjectOption], filters: [Step], actions: [Step] }
    private let model: AutomationViewModel
    private var shape: Shape?
    /// Says again what each part shows.
    private var live: [() -> Void] = []
    private let popover = NSPopover()
    private weak var addTrigger: NSView?
    private var observing: Observing?

    init(model: AutomationViewModel) {
        self.model = model
        super.init()
        popover.behavior = .transient
        observing = Observing { [weak self] in self?.update() }
    }
    isolated deinit { observing?.end(); popover.close() }

    private func update() {
        guard let draft = model.draft, let catalog = model.catalog else { return }
        func steps(_ kind: AutomationStep.Kind) -> [Step] {
            draft.steps.filter { $0.kind == kind }.map { step in
                let node = kind == .filter ? catalog.filter(step.type) : catalog.action(step.type)
                return Step(id: step.id, type: step.type, params: AutomationCatalog.visible(node?.params ?? [], values: step.params).map(\.key),
                            first: !model.canMove(step.id, by: -1), last: !model.canMove(step.id, by: 1))
            }
        }
        // Params of the selected triggers, each key once (the two Jira triggers share one JQL).
        var seen = Set<String>()
        let triggers = draft.trigger.types.compactMap(catalog.trigger)
        let params = AutomationCatalog.visible(triggers.flatMap(\.params).filter { seen.insert($0.key).inserted }, values: draft.trigger.params)
        let next = Shape(triggers: triggers.map(\.type), params: params.map(\.key), projects: model.projects.filter(\.hasGitHub), filters: steps(.filter), actions: steps(.action))
        if next != shape {
            shape = next
            live = []
            removeAll()
            build(draft, catalog, triggers, params)
            // The open list follows its button to where the triggers picked have moved it.
            if popover.isShown { popover.positioningRect = adding }
        }
        live.forEach { $0() }
    }

    private func build(_ draft: Automation, _ catalog: AutomationCatalog, _ triggers: [AutomationCatalog.Node], _ params: [AutomationCatalog.Param]) {
        let model = model
        add(SectionHeader(String(localized: "When"), detail: String(localized: "Any of these starts a run")), after: 14)
        add(trigger(draft, triggers, params))
        connect()
        let filters = draft.steps.filter { $0.kind == .filter }, actions = draft.steps.filter { $0.kind == .action }
        add(SectionHeader(String(localized: "Only if"), detail: filters.isEmpty ? String(localized: "No filters: every event continues") : String(localized: "Every filter must pass, top to bottom")), after: 14)
        for step in filters { add(card(step, catalog.filter(step.type), "line.3.horizontal.decrease", .warning), after: 10) }
        add(AddButton(String(localized: "Add Filter"), identifier: "automation-add-filter") { button in
            NSMenu(items: AddButton.items(catalog.filters) { model.addStep(.filter, type: $0) }).drop(under: button)
        }, wide: false)
        connect()
        add(SectionHeader(String(localized: "Then"), detail: actions.isEmpty ? String(localized: "Add at least one action")
                          : String(localized: "Runs in order. Errors stop the following actions unless configured to continue.")), after: 14)
        for step in actions { add(card(step, catalog.action(step.type), "arrow.right", .success), after: 10) }
        add(AddButton(String(localized: "Add Action"), identifier: "automation-add-action") { button in
            NSMenu(items: AddButton.items(catalog.actions) { model.addStep(.action, type: $0) }).drop(under: button)
        }, after: 28, wide: false)
        if !catalog.variables.isEmpty {
            add(NSTextField.note(String(localized: "Text fields accept \(catalog.variables.map { "{{\($0)}}" }.joined(separator: " "))"),
                                 font: .systemFont(ofSize: 12), color: Theme.palette.ink3.nsColor, selectable: true))
        }
    }

    /// The rule that carries one section down into the next.
    private func connect() {
        let place = NSView(), line = NSView.rule(vertical: true)
        place.addSubview(line)
        NSLayoutConstraint.activate([place.heightAnchor.constraint(equalToConstant: 44), line.leadingAnchor.constraint(equalTo: place.leadingAnchor, constant: 30),
                                     line.topAnchor.constraint(equalTo: place.topAnchor, constant: 6), line.heightAnchor.constraint(equalToConstant: 32)])
        add(place)
    }

    /// An outlined card, like the Dashboard's tiles at a smaller radius for the denser content.
    private func outlined(_ fill: (ColumnStack) -> Void) -> NSView {
        let card = PaintedView(), column = ColumnStack(spacing: 14)
        card.radius = 16
        card.layer?.cornerCurve = .continuous
        card.border = Theme.palette.hairline.nsColor
        fill(column)
        column.pin(to: card, insets: NSEdgeInsets(top: 18, left: 18, bottom: 18, right: 18))
        return card
    }

    /// A node's name line: its glyph, label and summary, then the card's own controls far right.
    private func title(_ glyph: String, _ tone: ThemeTone, _ name: String, _ summary: String?, _ controls: [NSView] = []) -> NSView {
        let tile = PaintedView(tone.ink.fill), icon = NSImageView(), words = ColumnStack(spacing: 2)
        tile.radius = 7
        icon.image = .glyph(glyph, size: 11, weight: .semibold)
        icon.contentTintColor = tone.ink.text
        icon.setAccessibilityElement(false)
        icon.fill(tile)
        NSLayoutConstraint.activate([tile.widthAnchor.constraint(equalToConstant: 26), tile.heightAnchor.constraint(equalToConstant: 26)])
        words.add(NSTextField.line(name, font: .systemFont(ofSize: 13.5, weight: .semibold)))
        if let summary, !summary.isEmpty { words.add(NSTextField.note(summary, font: .systemFont(ofSize: 12), color: Theme.palette.ink3.nsColor)) }
        let row = NSStackView(views: [tile, words] + controls)
        row.give(words)
        row.spacing = 6
        row.setCustomSpacing(12, after: tile)
        return row
    }

    private func trigger(_ draft: Automation, _ nodes: [AutomationCatalog.Node], _ params: [AutomationCatalog.Param]) -> NSView {
        let model = model
        return outlined { card in
            if nodes.isEmpty { card.add(title("bolt.fill", .accent, String(localized: "No trigger yet"), String(localized: "Choose what starts this automation."))) }
            for node in nodes {
                card.add(title("bolt.fill", .accent, node.localizedLabel, node.localizedSummary,
                               [OutlineButton("xmark", label: String(localized: "Remove trigger")) { model.toggleTrigger(node.type) }]))
            }
            for param in params { field(param, in: card, value: { model.draft?.trigger.params[param.key] }) { model.setTriggerParam(param.key, $0) } }
            addTrigger = card.add(AddButton(String(localized: "Add Trigger"), identifier: "automation-add-trigger") { [weak self] _ in self?.offerTriggers() }, wide: false)
            if !draft.trigger.types.contains(where: { $0.hasPrefix("jira.") }) { scope(card) }
        }
    }
    /// Hung from the chain, which stays, rather than the button, which is made again with each trigger picked.
    private func offerTriggers() {
        popover.contentViewController = TriggerList(model: model)
        popover.show(relativeTo: adding, of: self, preferredEdge: .maxY)
    }
    /// Where Add Trigger stands.
    private var adding: NSRect {
        layoutSubtreeIfNeeded()
        return addTrigger.map { convert($0.bounds, from: $0) } ?? .zero
    }

    /// Which projects' pull requests the trigger listens to, as the Dashboard's filter tags.
    private func scope(_ card: ColumnStack) {
        let model = model, projects = model.projects.filter(\.hasGitHub), flow = FlowBar(gap: 8, lineGap: 8)
        card.add(Self.label(String(localized: "Projects")), after: 8)
        let all = FilledTag(String(localized: "All projects"), height: 28) { model.setAllProjects(model.draft?.trigger.projects.isEmpty == false) }
        let tags = projects.map { project in (project.id, FilledTag(project.name, height: 28) { model.toggleProject(project.id) }) }
        flow.show([all] + tags.map(\.1))
        card.add(flow, after: 8)
        if projects.isEmpty {
            card.add(NSTextField.note(String(localized: "No project has a GitHub repository yet."), font: .systemFont(ofSize: 12), color: Theme.palette.ink3.nsColor))
        }
        live.append {
            let picked = model.draft?.trigger.projects ?? []
            all.active = picked.isEmpty
            for (id, tag) in tags { tag.active = picked.contains(id) }
        }
    }

    private func card(_ step: AutomationStep, _ node: AutomationCatalog.Node?, _ glyph: String, _ tone: ThemeTone) -> NSView {
        let model = model, id = step.id
        return outlined { card in
            let up = OutlineButton("chevron.up", label: String(localized: "Move up")) { model.moveStep(id, by: -1) }
            let down = OutlineButton("chevron.down", label: String(localized: "Move down")) { model.moveStep(id, by: 1) }
            up.isEnabled = model.canMove(id, by: -1)
            down.isEnabled = model.canMove(id, by: 1)
            card.add(title(glyph, tone, node?.localizedLabel ?? step.type, node?.localizedSummary,
                           [up, down, OutlineButton("trash", label: String(localized: "Remove")) { model.removeStep(id) }]))
            if node == nil {
                card.add(NSTextField.note(String(localized: "This app does not know this step. It may come from a newer version."), font: .systemFont(ofSize: 12), color: Theme.palette.warn.nsColor))
            }
            let now = { model.draft?.steps.first { $0.id == id } }
            for param in AutomationCatalog.visible(node?.params ?? [], values: step.params) {
                field(param, in: card, value: { now()?.params[param.key] }) { model.setParam(step: id, key: param.key, value: $0) }
            }
            if step.kind == .action {
                let words = String(localized: "Continue if this fails"), goes = SwitchButton(label: words) { model.setContinueOnError(step: id, $0) }
                goes.toolTip = String(localized: "Record the failure and still run the actions after this one.")
                card.add(Self.switched(goes, words))
                live.append { goes.isOn = now()?.continueOnError ?? false }
            }
        }
    }

    private static func label(_ text: String) -> NSTextField { .line(text, font: .systemFont(ofSize: 12, weight: .medium), color: Theme.palette.ink2.nsColor) }
    private static func switched(_ button: SwitchButton, _ words: String) -> NSView {
        NSStackView.bar([NSTextField.line(words, font: .systemFont(ofSize: 12.5), color: Theme.palette.ink2.nsColor), button])
    }

    /// One param, drawn by its catalogue kind.
    private func field(_ param: AutomationCatalog.Param, in card: ColumnStack, value: @escaping () -> ParamValue?, set: @escaping (ParamValue) -> Void) {
        let column = card.add(ColumnStack(spacing: 6)), name = param.localizedLabel, hint = param.placeholder ?? ""
        if param.kind != "bool" { column.add(Self.label(name)) }
        switch param.kind {
        case "bool":
            let button = SwitchButton(label: name) { set(.flag($0)) }
            column.add(Self.switched(button, name))
            live.append { button.isOn = value()?.flag ?? false }
        case "enum":
            let choice = FaceChoice<String>(name) { set(.text($0)) }
            column.add(choice, wide: false).widthAnchor.constraint(equalToConstant: 280).isActive = true
            live.append {
                choice.show((param.options ?? []).map { ($0.value, $0.localizedLabel) }, selection: value()?.text ?? param.default?.text ?? param.options?.first?.value ?? "")
            }
        case "number":
            let box = FaceField(hint, label: name) { set(Double($0).map(ParamValue.number) ?? ($0.isEmpty ? .null : .text($0))) }
            column.add(box, wide: false).widthAnchor.constraint(equalToConstant: 110).isActive = true
            live.append {
                // "1." is 1 to the model: what is typed stands until it means something else.
                let text = value()?.text ?? ""
                if box.field.currentEditor() == nil || Double(box.field.text) != Double(text) { box.field.text = text }
            }
        case "template", "script":
            let script = param.kind == "script"
            let box = column.add(PlainTextBox.faced(hint, label: name, code: script ? 12 : nil, lines: script ? 3 ... 10 : 1 ... 5) { set(.text($0)) })
            live.append { box.text = value()?.text ?? "" }
        default:
            let box = column.add(FaceField(hint, label: name, code: param.kind == "jql" ? 12 : nil) { set(.text($0)) })
            live.append { box.field.text = value()?.text ?? "" }
        }
        if let help = param.localizedHelp { column.add(NSTextField.note(help, font: .systemFont(ofSize: 11.5), color: Theme.palette.ink3.nsColor)) }
    }
}
