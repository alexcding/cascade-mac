import AppKit

/// The model panel: Synara's composer picker, native, wherever a model is picked. Tabs, ★ for the
/// presets then one per agent, a search field, rows a click picks, and under them the current
/// model's traits as Synara's footer draws them: the effort slider with speed and reset, then
/// thinking and the context window. A star pins a model at the effort it is at. As in Synara,
/// a model picked stays open for its effort; a preset carries its own, and picking the current
/// model again closes. Opens on the presets when there are any. In a session's toolbar the one
/// agent's running model is marked and the presets' shortcuts are edited from the ★ tab; starting
/// a session, every agent has a tab, a tab click picks that agent, and the CLI's own default is on
/// offer.
final class AgentModelPanel: NSView {
    /// One agent's tab: its catalog, nil until read, whether it is being read, and why it cannot
    /// be picked, when it cannot (not installed, not signed in).
    struct Agent: Identifiable, Equatable {
        let agent: SessionAgent
        var catalog: AgentCatalog?
        var loading = false
        var unavailable: String?
        var id: String { agent.rawValue }
    }
    /// What it shows, read again as the models it comes from change.
    struct Shown {
        var agents: [Agent]
        /// The agent whose model is marked, and that model; nil for the CLI's own default.
        var currentAgent: SessionAgent
        var current: AgentSelection?
        var canChoose = true
        /// The current model's traits, drawn in the footer.
        var traits: AgentModelTraits?
        var editable: Bool { agents.contains { $0.agent == currentAgent } }
    }
    struct Actions {
        var accountPickers: [AccountProvider: SessionAccountPicker] = [:]
        var isCurrent: (SessionAgent, AgentSelection) -> Bool
        var chooseAgent: (SessionAgent) -> Void = { _ in }
        /// A pick: the agent and its model and effort, or nil for the CLI's own default.
        var choose: (SessionAgent, AgentSelection?) -> Void
        var effort: (String) -> Void = { _ in }
        var fastMode: (Bool) -> Void = { _ in }
        var thinking: (Bool) -> Void = { _ in }
        var context: (String) -> Void = { _ in }
        var reset: () -> Void = {}
    }
    fileprivate enum Tab: Hashable { case starred, agent(SessionAgent) }
    /// What is looked at in it.
    @Observable final class Look {
        fileprivate var tab: Tab = .starred
        var query = ""
        /// The row the keyboard is on, from the search field's arrows.
        var highlighted: String?
        var editing = false
        var presets: [SessionAgent: [AgentPreset]] = [:]
    }

    private let shown: () -> Shown
    private let actions: Actions
    private let dismiss: () -> Void
    /// Offers the CLI's own default as a row: a session not started yet may keep it.
    private let offersDefault: Bool
    /// Edits the presets' shortcuts from the ★ tab: in a session's toolbar, where they switch it.
    private let editsShortcuts: Bool
    private let store: AgentPresetStore
    private let look = Look()

    private let page = NSStackView()
    private let tabs = NSStackView()
    private var tabViews: [(tab: Tab, view: PanelTab)] = []
    private let search: LineField
    private let scroll = NSScrollView(), list = FlippedStack()
    private var listTall: NSLayoutConstraint?
    private let footer = NSStackView(), footerRule = AgentModelPanel.rule()
    private let card = EffortCard()
    private let account = FooterRow(), thinking = FooterRow(), context = FooterRow(), shortcuts = FooterRow()
    private var rowViews: [RowView] = []
    private var rowLooks: [RowView.Look] = []
    private var note: String?
    private var editor: (view: AgentPresetEditor, page: NSStackView)?
    private var pageEdges: [NSLayoutConstraint] = []
    private var observing: [Observing] = []

    init(offersDefault: Bool = false, editsShortcuts: Bool = false, shown: @escaping () -> Shown, actions: Actions, dismiss: @escaping () -> Void,
         store: AgentPresetStore = AgentPresetStore()) {
        self.shown = shown
        self.actions = actions
        self.dismiss = dismiss
        self.offersDefault = offersDefault
        self.editsShortcuts = editsShortcuts
        self.store = store
        search = LineField(String(localized: "Search models…")).plain()
        super.init(frame: .zero)
        let now = shown()
        look.presets = Dictionary(uniqueKeysWithValues: now.agents.map { ($0.agent, store.presets(for: $0.agent)) })
        look.tab = look.presets.values.contains { !$0.isEmpty } ? .starred : .agent(now.currentAgent)
        build()
        observing = [
            // Nothing to edit once the agent is gone.
            Observing(changed: { [look] in look.editing && !shown().editable }) { [look] in if $0 { look.editing = false } },
            Observing { [weak self] in self?.update() },
        ]
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    isolated deinit { observing.forEach { $0.end() } }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { DispatchQueue.main.async { [weak self] in self?.focusSearch() } }
    }
    private func focusSearch() { if !look.editing { window?.makeFirstResponder(search) } }

    // MARK: Rows

    private func rows(_ now: Shown) -> [AgentModelRow] {
        switch look.tab {
        case .starred:
            now.agents.flatMap { entry in
                AgentModelPanelRows.starred(look.presets[entry.agent] ?? [], of: entry.agent, in: entry.catalog, query: look.query) { actions.isCurrent(entry.agent, $0) }
            }
        case .agent(let agent):
            now.agents.first { $0.agent == agent }?.catalog.map {
                AgentModelPanelRows.models(in: $0, of: agent, query: look.query, current: agent == now.currentAgent ? now.current : nil, offersDefault: offersDefault)
            } ?? []
        }
    }
    private func catalog(of agent: SessionAgent) -> AgentCatalog { shown().agents.first { $0.agent == agent }?.catalog ?? AgentCatalog() }
    private func set(_ value: [AgentPreset], for agent: SessionAgent) {
        look.presets[agent] = value
        store.set(value, for: agent)
    }
    private func isStarred(_ row: AgentModelRow) -> Bool {
        row.preset != nil || row.model.map { AgentModelPanelRows.isStarred($0, in: look.presets[row.agent] ?? [], catalog: catalog(of: row.agent)) } ?? false
    }

    /// The effort a model row would run at; a ★ row pins its own.
    private func carried(_ row: AgentModelRow) -> AgentSelection? {
        guard row.preset == nil, let model = row.model else { return nil }
        let now = shown()
        return AgentModelPanelRows.selection(of: model, carrying: row.agent == now.currentAgent ? now.current : nil)
    }

    private func pick(_ row: AgentModelRow) {
        guard shown().canChoose, row.model != nil || row.isDefault else { return }
        // A model picked stays open for its effort, as Synara's slider mode does: a preset
        // carries its own, picking the current model again is the "done" gesture, and a model
        // with no ladder to tune closes too.
        let keepOpen = row.preset == nil && !row.selected && !row.isDefault && !(row.model?.efforts.isEmpty ?? true)
        if row.isDefault { actions.choose(row.agent, nil) } else if let preset = row.preset { actions.choose(row.agent, preset.selection) } else if let selection = carried(row) { actions.choose(row.agent, selection) }
        if !keepOpen { dismiss() }
    }

    /// A ★ row's star takes that preset off. A model row's stars the model at the effort it would
    /// run at, or, starred at any effort already, takes every star of it off.
    private func toggleStar(_ row: AgentModelRow) {
        let catalog = catalog(of: row.agent), current = look.presets[row.agent] ?? []
        if let preset = row.preset {
            set(AgentModelPanelRows.toggle(preset.selection, in: current, catalog: catalog), for: row.agent)
        } else if let model = row.model {
            set(isStarred(row)
                ? AgentModelPanelRows.unstar(model, in: current, catalog: catalog)
                : AgentModelPanelRows.toggle(AgentModelPanelRows.selection(of: model, carrying: carried(row)), in: current, catalog: catalog),
                for: row.agent)
        }
    }

    private func go(to tab: Tab) {
        look.tab = tab
        look.query = ""
        look.highlighted = nil
        focusSearch()
        if case .agent(let agent) = tab { actions.chooseAgent(agent) }
    }
    /// Tab walks the tabs, as in Synara, instead of leaving the search field.
    private func cycleTab(_ delta: Int) {
        let tabs: [Tab] = [.starred] + shown().agents.filter { $0.unavailable == nil }.map { .agent($0.agent) }
        guard let index = tabs.firstIndex(of: look.tab) else { return }
        go(to: tabs[(index + delta + tabs.count) % tabs.count])
    }
    private func move(_ delta: Int) {
        let rows = rows(shown())
        guard !rows.isEmpty else { return }
        let index = rows.firstIndex { $0.id == look.highlighted }.map { ($0 + delta + rows.count) % rows.count } ?? (delta > 0 ? 0 : rows.count - 1)
        look.highlighted = rows[index].id
    }

    // MARK: Parts

    private static func rule() -> PaintedView {
        let rule = PaintedView(Theme.palette.chatPanelBorder.nsColor)
        rule.heightAnchor.constraint(equalToConstant: 1).isActive = true
        return rule
    }

    private func build() {
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityIdentifier("agent-model-panel")
        translatesAutoresizingMaskIntoConstraints = false
        page.orientation = .vertical
        page.spacing = 0
        page.alignment = .leading
        page.detachesHiddenViews = true
        tabs.spacing = 2
        tabs.edgeInsets = NSEdgeInsets(top: 4, left: 8, bottom: 4, right: 8)

        let glass = NSImageView(image: NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)!.withSymbolConfiguration(.init(pointSize: 12, weight: .medium))!)
        glass.contentTintColor = Theme.palette.chatPanelMuted.nsColor.faded(0.55)
        glass.setAccessibilityElement(false)
        glass.setContentHuggingPriority(.required, for: .horizontal)
        search.font = .systemFont(ofSize: 13)
        search.textColor = Theme.palette.chatPanelText.nsColor
        search.typed = { [look] in look.query = $0; look.highlighted = nil }
        // Return takes the row the arrows are on, or the top hit.
        search.submitted = { [weak self] in
            guard let self else { return }
            let rows = rows(shown())
            if let row = rows.first(where: { $0.id == self.look.highlighted }) ?? rows.first { pick(row) }
        }
        search.keys = { [weak self] command in
            switch command {
            case #selector(NSResponder.moveDown(_:)): self?.move(1)
            case #selector(NSResponder.moveUp(_:)): self?.move(-1)
            case #selector(NSResponder.insertTab(_:)): self?.cycleTab(1)
            case #selector(NSResponder.insertBacktab(_:)): self?.cycleTab(-1)
            default: return false
            }
            return true
        }
        let line = NSStackView(views: [glass, search])
        line.spacing = 8
        line.edgeInsets = NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 12)
        line.heightAnchor.constraint(equalToConstant: 34).isActive = true

        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 1
        list.edgeInsets = NSEdgeInsets(top: 4, left: 4, bottom: 4, right: 4)
        list.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = list
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.automaticallyAdjustsContentInsets = false
        list.widthAnchor.constraint(equalToConstant: 300).isActive = true
        let tall = scroll.heightAnchor.constraint(equalToConstant: 80)
        tall.isActive = true
        listTall = tall

        footer.orientation = .vertical
        footer.spacing = 1
        footer.detachesHiddenViews = true
        footer.edgeInsets = NSEdgeInsets(top: 4, left: 4, bottom: 4, right: 4)
        for part in [account, card, thinking, context, shortcuts] as [NSView] {
            footer.addArrangedSubview(part)
            part.widthAnchor.constraint(equalToConstant: 292).isActive = true
        }
        card.effort = actions.effort
        card.fastMode = actions.fastMode
        card.reset = actions.reset
        shortcuts.show(String(localized: "Shortcuts…"), value: nil)
        shortcuts.toolTip = String(localized: "Give the presets keyboard shortcuts")
        shortcuts.chosen = { [look] in look.editing = true }

        for part in [tabs, Self.rule(), line, Self.rule(), scroll, footerRule, footer] as [NSView] {
            page.addArrangedSubview(part)
            part.widthAnchor.constraint(equalToConstant: 300).isActive = true
        }
        put(page)
    }

    /// One page or the other, which the panel is then as large as.
    private func put(_ view: NSView) {
        NSLayoutConstraint.deactivate(pageEdges)
        subviews.forEach { $0.removeFromSuperview() }
        view.translatesAutoresizingMaskIntoConstraints = false
        addSubview(view)
        pageEdges = [view.topAnchor.constraint(equalTo: topAnchor), view.bottomAnchor.constraint(equalTo: bottomAnchor),
                     view.leadingAnchor.constraint(equalTo: leadingAnchor), view.trailingAnchor.constraint(equalTo: trailingAnchor)]
        NSLayoutConstraint.activate(pageEdges)
    }

    private func update() {
        let now = shown()
        guard !look.editing else { return edit(now) }
        if editor != nil { editor = nil; put(page); focusSearch() }
        showTabs(now)
        if search.stringValue != look.query { search.stringValue = look.query }
        search.placeholderString = look.tab == .starred ? String(localized: "Search starred…") : String(localized: "Search models…")
        showRows(now)
        showFooter(now)
    }

    /// The presets' shortcuts. The editor drops a preset naming a model the CLI no longer lists, as it cannot run.
    private func edit(_ now: Shown) {
        guard let entry = now.agents.first(where: { $0.agent == now.currentAgent }) else { return }
        let catalog = entry.catalog ?? AgentCatalog(), presets = (look.presets[entry.agent] ?? []).filter { catalog.model($0.selection.model) != nil }
        if let editor { return editor.view.show(catalog: catalog, presets: presets) }
        let view = AgentPresetEditor(catalog: catalog, presets: presets) { [weak self] in self?.set($0, for: entry.agent) }
        let done = PressButton(String(localized: "Done")) { [look] in look.editing = false }
        done.keyEquivalent = "\r"
        let foot = NSStackView(views: [done])
        foot.edgeInsets = NSEdgeInsets(top: 0, left: 14, bottom: 14, right: 14)
        let stack = NSStackView(views: [view, foot])
        stack.orientation = .vertical
        stack.alignment = .trailing
        stack.spacing = 0
        editor = (view, stack)
        put(stack)
    }

    private func showTabs(_ now: Shown) {
        let wanted: [Tab] = [.starred] + now.agents.map { .agent($0.agent) }
        if tabViews.map(\.tab) != wanted {
            tabs.arrangedSubviews.forEach { $0.removeFromSuperview() }
            tabViews = wanted.map { tab in (tab, PanelTab(tab == .starred ? nil : { if case .agent(let agent) = tab { agent } else { nil } }()) { [weak self] in self?.go(to: tab) }) }
            tabViews.forEach { tabs.addView($0.view, in: .leading) }
        }
        for (tab, view) in tabViews {
            let entry = now.agents.first { .agent($0.agent) == tab }
            view.show(selected: tab == look.tab, help: entry.map { $0.unavailable ?? $0.agent.label } ?? String(localized: "Starred"), enabled: entry?.unavailable == nil)
        }
    }

    private func showRows(_ now: Shown) {
        let rows = rows(now), note = note(rows, now)
        let marks = look.tab == .starred && now.agents.count > 1
        let looks = note != nil ? [] : rows.map {
            RowView.Look(row: $0, mark: marks, starred: isStarred($0), enabled: now.canChoose, shortcut: $0.preset?.shortcut?.title)
        }
        if looks != rowLooks || note != self.note || list.arrangedSubviews.isEmpty {
            rowLooks = looks
            self.note = note
            list.arrangedSubviews.forEach { $0.removeFromSuperview() }
            rowViews = looks.map { look in RowView(look, pick: { [weak self] in self?.pick(look.row) }, star: { [weak self] in self?.toggleStar(look.row) }) }
            for view in rowViews {
                list.addArrangedSubview(view)
                view.widthAnchor.constraint(equalToConstant: 292).isActive = true
            }
            if let note {
                let words = NSTextField.note(note, font: .systemFont(ofSize: 12), color: Theme.palette.chatPanelMuted.nsColor), holder = NSStackView(views: [words])
                words.preferredMaxLayoutWidth = 272
                holder.edgeInsets = NSEdgeInsets(top: 12, left: 10, bottom: 12, right: 10)
                list.addArrangedSubview(holder)
            }
            // As tall as its rows, up to a cap; past it, it scrolls.
            let tall = list.fittingSize.height
            listTall?.constant = min(max(tall, 80), 220)
            scroll.verticalScrollElasticity = tall > 220 ? .automatic : .none
        }
        for view in rowViews {
            let on = view.look.row.id == look.highlighted
            if on != view.lit { view.lit = on; if on { view.scrollToVisible(view.bounds) } }
        }
    }

    /// What the list says instead of rows: a tab with nothing to list, or a search with no hit.
    private func note(_ rows: [AgentModelRow], _ now: Shown) -> String? {
        if case .agent(let agent) = look.tab, let shown = now.agents.first(where: { $0.agent == agent }), shown.catalog == nil {
            if let unavailable = shown.unavailable { return unavailable }
            if shown.agent == .shell { return String(localized: "A shell has no model to choose.") }
            return shown.loading ? String(localized: "Loading models…")
                                 : String(localized: "No models to choose from: the agent starts on its default.")
        }
        guard rows.isEmpty else { return nil }
        if !look.query.trimmingCharacters(in: .whitespaces).isEmpty { return String(localized: "No matches") }
        return look.tab == .starred
            ? String(localized: "Star a model to pin it here together with its effort, then pick it in one click.")
            : String(localized: "No models found")
    }

    /// The current model's traits, as Synara's footer: the effort slider card, then a row each
    /// for thinking and the context window, with a menu; and the way to the presets' shortcuts.
    private func showFooter(_ now: Shown) {
        if let provider = now.currentAgent.driver?.accountProvider, let picker = actions.accountPickers[provider],
           let options = picker.options(for: now.currentAgent) {
            account.isHidden = false
            account.show(picker.title, value: picker.value)
            account.toolTip = picker.value
            account.setAccessibilityIdentifier("session-account-picker")
            account.chosen = { [weak account] in
                guard let account else { return }
                let follow = MenuCommand(String(localized: "Use Settings"), on: picker.selection == nil) { picker.choose(nil) }
                let choices = options.map { option in
                    MenuCommand(picker.menuTitle(option), on: picker.selection == option) { picker.choose(option) }
                }
                NSMenu(items: [follow] + choices).drop(under: account)
            }
        } else {
            account.isHidden = true
        }
        let traits = now.traits
        card.isHidden = traits?.effortLevels.isEmpty ?? true
        if let traits, !card.isHidden { card.show(traits, enabled: now.canChoose) }
        thinking.isHidden = traits?.thinking == nil
        if let on = traits?.thinking {
            menu(in: thinking, String(localized: "Thinking"), value: on ? "on" : "off", defaultValue: "on",
                 options: [.init(value: "on", label: String(localized: "On")), .init(value: "off", label: String(localized: "Off"))], enabled: now.canChoose) { [actions] in actions.thinking($0 == "on") }
        }
        context.isHidden = traits?.context == nil
        if let window = traits?.context {
            menu(in: context, window.label, value: window.value ?? window.defaultValue ?? "", defaultValue: window.defaultValue, options: window.options, enabled: now.canChoose, choose: actions.context)
        }
        shortcuts.isHidden = !(editsShortcuts && look.tab == .starred)
        footer.isHidden = account.isHidden && (traits?.isEmpty ?? true) && shortcuts.isHidden
        footerRule.isHidden = footer.isHidden
    }

    /// A trait row: what it is set to, and a menu of what it can be, the default said.
    private func menu(in row: FooterRow, _ title: String, value: String, defaultValue: String?, options: [AgentModelTraits.Level], enabled: Bool, choose: @escaping (String) -> Void) {
        row.show(title, value: options.first { $0.value == value }?.label ?? value)
        row.isEnabled = enabled
        row.chosen = { [weak row] in
            guard let row else { return }
            NSMenu(items: options.map { option in
                MenuCommand(option.value == defaultValue ? String(localized: "\(option.label) (default)") : option.label, on: value == option.value) { choose(option.value) }
            }).drop(under: row)
        }
    }

    private final class FlippedStack: NSStackView { override var isFlipped: Bool { true } }
}

/// A row: its agent's mark where presets of several agents mix, the name, a preset's effort beside
/// it, the preset's shortcut, and its star. The current one is marked.
private final class RowView: HoverTile {
    struct Look: Equatable {
        let row: AgentModelRow
        let mark: Bool, starred: Bool, enabled: Bool
        let shortcut: String?
    }
    let look: Look
    var lit = false { didSet { fill() } }
    private let pick: () -> Void
    private let star: GlyphButton?

    init(_ look: Look, pick: @escaping () -> Void, star: @escaping () -> Void) {
        self.look = look
        self.pick = pick
        let row = look.row, muted = Theme.palette.chatPanelMuted.nsColor, font = NSFont.systemFont(ofSize: 12.5)
        if row.isDefault { self.star = nil } else {
            let button = GlyphButton(look.starred ? "star.fill" : "star", size: 11, weight: .medium, side: 20,
                                     label: look.starred ? String(localized: "Remove \(row.name) from starred") : String(localized: "Star \(row.name) with its current effort"),
                                     identifier: "agent-model-star", press: star)
            button.contentTintColor = look.starred ? Theme.palette.chatPanelStar.nsColor : muted.faded(0.5)
            button.isEnabled = row.model != nil || row.preset != nil
            self.star = button
        }
        super.init(radius: 6)
        over = Theme.palette.chatPanelHover.nsColor
        refusesFirstResponder = true
        var parts: [NSView] = []
        if look.mark {
            let icon = NSImageView()
            icon.showMark(row.agent.rawValue)
            icon.widthAnchor.constraint(equalToConstant: 16).isActive = true
            icon.heightAnchor.constraint(equalToConstant: 16).isActive = true
            parts.append(icon)
        }
        let name = NSTextField.line(row.name, font: font, color: Theme.palette.chatPanelText.nsColor)
        parts.append(name)
        if let detail = row.detail {
            let words = NSTextField.line(detail, font: font, color: muted)
            words.setContentCompressionResistancePriority(.init(200), for: .horizontal)
            parts.append(words)
        }
        var trailing: [NSView] = []
        if let shortcut = look.shortcut {
            let words = NSTextField.line(shortcut, font: .systemFont(ofSize: 10, weight: .medium), color: muted), badge = PaintedView(Theme.palette.chatPanelHover.nsColor)
            words.setContentCompressionResistancePriority(.required, for: .horizontal)
            words.translatesAutoresizingMaskIntoConstraints = false
            badge.radius = 4
            badge.addSubview(words)
            NSLayoutConstraint.activate([words.leadingAnchor.constraint(equalTo: badge.leadingAnchor, constant: 3), words.trailingAnchor.constraint(equalTo: badge.trailingAnchor, constant: -3),
                                         words.topAnchor.constraint(equalTo: badge.topAnchor, constant: 2), words.bottomAnchor.constraint(equalTo: badge.bottomAnchor, constant: -2)])
            trailing.append(badge)
        }
        if let star = self.star { trailing.append(star) }
        let bar = NSStackView.bar(parts, trailing, spacing: 6)
        bar.translatesAutoresizingMaskIntoConstraints = false
        addSubview(bar)
        NSLayoutConstraint.activate([bar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8), bar.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
                                     bar.centerYAnchor.constraint(equalTo: centerYAnchor), heightAnchor.constraint(equalToConstant: 28)])
        let available = row.model != nil || row.isDefault
        alphaValue = available ? 1 : 0.64
        isEnabled = look.enabled && available
        describe([row.name, row.detail].compactMap(\.self).joined(separator: " "), identifier: "agent-model-row")
        for element in [self, cell].compactMap({ $0 as? any NSAccessibilityProtocol }) { element.setAccessibilitySelected(row.selected) }
        fill()
    }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 28) }
    private func fill() {
        rest = lit ? Theme.palette.chatPanelHover.nsColor : look.row.selected ? Theme.palette.chatPanelSelected.nsColor : nil
    }
    /// The star is its own to press; the rest of the row is the row's.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard super.hitTest(point) != nil else { return nil }
        if let star, star.isEnabled, star.bounds.contains(star.convert(point, from: superview)) { return star }
        return self
    }
    override func press() { pick() }
}

/// A tab of the panel's strip, as Synara draws it: muted until it is the open one, which
/// reads in plain text over a line in the accent; filled under the pointer.
private final class PanelTab: HoverTile {
    private let chosen: () -> Void
    private let icon = NSImageView(), line = PaintedView(Theme.palette.chatPanelAccent.nsColor)
    private let agent: SessionAgent?
    private var selected = false

    init(_ agent: SessionAgent?, chosen: @escaping () -> Void) {
        self.agent = agent
        self.chosen = chosen
        super.init(radius: 8)
        over = Theme.palette.chatPanelHover.nsColor
        refusesFirstResponder = true
        if let agent { icon.showMark(agent.rawValue) } else {
            icon.image = NSImage(systemSymbolName: "star.fill", accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 13, weight: .semibold))
        }
        icon.setAccessibilityElement(false)
        line.radius = 1
        addSubview(icon)
        addSubview(line)
    }
    override var intrinsicContentSize: NSSize { NSSize(width: 32, height: 28) }
    func show(selected: Bool, help: String, enabled: Bool) {
        self.selected = selected
        line.isHidden = !selected
        isEnabled = enabled
        alphaValue = enabled ? 1 : 0.5
        toolTip = help
        describe(help)
        for element in [self, cell].compactMap({ $0 as? any NSAccessibilityProtocol }) { element.setAccessibilitySelected(selected) }
        tint()
    }
    private func tint() {
        guard agent == nil else { return }
        icon.contentTintColor = selected || hovering ? Theme.palette.chatPanelText.nsColor : Theme.palette.chatPanelMuted.nsColor.faded(0.7)
    }
    override func hover(_ on: Bool) { super.hover(on); tint() }
    override func layout() {
        super.layout()
        icon.frame = NSRect(x: bounds.midX - 8, y: bounds.midY - 8, width: 16, height: 16)
        line.frame = NSRect(x: 6, y: bounds.height, width: bounds.width - 12, height: 2)
    }
    override func press() { chosen() }
}

/// A footer row: a title, and what it is set to with a chevron when a menu opens from it; filled
/// under the pointer.
private final class FooterRow: HoverTile {
    var chosen: () -> Void = {}
    private let name = NSTextField.line(font: .systemFont(ofSize: 12.5)), value = NSTextField.line(font: .systemFont(ofSize: 12.5), color: Theme.palette.chatPanelText.nsColor)
    private let chevron = NSImageView(image: NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)!.withSymbolConfiguration(.init(pointSize: 9, weight: .semibold))!)

    init() {
        super.init(radius: 6)
        over = Theme.palette.chatPanelHover.nsColor
        refusesFirstResponder = true
        chevron.contentTintColor = Theme.palette.chatPanelMuted.nsColor
        chevron.setAccessibilityElement(false)
        let bar = NSStackView.bar([name], [value, chevron], spacing: 6)
        bar.translatesAutoresizingMaskIntoConstraints = false
        addSubview(bar)
        NSLayoutConstraint.activate([bar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8), bar.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
                                     bar.centerYAnchor.constraint(equalTo: centerYAnchor), heightAnchor.constraint(equalToConstant: 28)])
    }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 28) }
    func show(_ title: String, value set: String?) {
        name.stringValue = title
        name.textColor = set == nil ? Theme.palette.chatPanelText.nsColor : Theme.palette.chatPanelMuted.nsColor
        value.stringValue = set ?? ""
        value.isHidden = set == nil
        chevron.isHidden = set == nil
        describe([title, set].compactMap(\.self).joined(separator: ", "))
    }
    override func press() { chosen() }
}

/// The effort as Synara's slider card (`ComposerEffortSliderCard`): speed on the left where the
/// model has it, the level's name in the accent, reset to defaults on the right, and the ladder as
/// a stepped slider, every level one stop.
private final class EffortCard: NSStackView {
    var effort: (String) -> Void = { _ in }
    var fastMode: (Bool) -> Void = { _ in }
    var reset: () -> Void = {}
    private var traits: AgentModelTraits?
    private lazy var speed = GlyphButton("bolt", size: 12, weight: .medium, side: 24, label: String(localized: "Fast mode")) { [weak self] in
        if let self, let traits { fastMode(!traits.fastModeEnabled) }
    }
    private lazy var back = GlyphButton("arrow.counterclockwise", size: 12, weight: .medium, side: 24, label: String(localized: "Reset to defaults")) { [weak self] in self?.reset() }
    private let level = NSTextField.line(font: .systemFont(ofSize: 12.5, weight: .medium), color: Theme.palette.chatPanelAccent.nsColor)
    private let slider = EffortSlider()
    private let locked = NSTextField.note(String(localized: "Remove Ultrathink from the prompt to change effort."), font: .systemFont(ofSize: 12), color: Theme.palette.chatPanelMuted.nsColor)

    init() {
        super.init(frame: .zero)
        orientation = .vertical
        spacing = 4
        detachesHiddenViews = true
        edgeInsets = NSEdgeInsets(top: 2, left: 4, bottom: 4, right: 4)
        setAccessibilityIdentifier("agent-effort-card")
        level.alignment = .center
        level.setContentHuggingPriority(.init(1), for: .horizontal)
        let muted = Theme.palette.chatPanelMuted.nsColor.faded(0.7)
        speed.contentTintColor = muted
        back.contentTintColor = muted
        let top = NSStackView(views: [speed, level, back])
        top.spacing = 4
        locked.preferredMaxLayoutWidth = 276
        for (part, inset) in [(top, 8), (slider, 12), (locked, 16)] as [(NSView, CGFloat)] {
            addArrangedSubview(part)
            part.widthAnchor.constraint(equalTo: widthAnchor, constant: -inset).isActive = true
        }
        slider.landed = { [weak self] index in
            guard let self, let traits, traits.effortLevels.indices.contains(index) else { return }
            effort(traits.effortLevels[index].value)
        }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ traits: AgentModelTraits, enabled: Bool) {
        self.traits = traits
        let fast = traits.fastModeEnabled, label = fast ? String(localized: "Standard speed") : String(localized: "Fast mode")
        speed.image = NSImage(systemSymbolName: fast ? "bolt.fill" : "bolt", accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 12, weight: .medium))
        speed.contentTintColor = fast ? Theme.palette.chatPanelAccent.nsColor : Theme.palette.chatPanelMuted.nsColor.faded(0.7)
        speed.toolTip = label
        speed.describe(label)
        // Its room is kept where the model has one speed, so the level's name stays in the middle.
        speed.alphaValue = traits.supportsFastMode ? 1 : 0
        speed.isEnabled = enabled && traits.supportsFastMode
        let canReset = fast || !(traits.locked || traits.effort == traits.defaultEffort)
        back.isEnabled = enabled && canReset
        back.alphaValue = canReset ? 1 : 0.35
        let name = traits.effortLevels.indices.contains(traits.ladderIndex) ? traits.effortLevels[traits.ladderIndex].label : nil
        level.stringValue = traits.statusLabel ?? name ?? String(localized: "Effort")
        slider.show(count: traits.effortLevels.count, index: traits.ladderIndex, enabled: enabled && !traits.locked)
        locked.isHidden = !traits.locked
    }
}

/// A stepped slider on the panel's accent, every stop a dot under the thumb's centre; the fill
/// runs to the thumb. A drag or a click lands on the nearest stop.
private final class EffortSlider: NSView {
    var landed: (Int) -> Void = { _ in }
    private var count = 0, index = 0, enabled = true
    private var dragging: Int?
    private let track = PaintedView(Theme.palette.chatPanelText.nsColor.faded(0.14)), run = PaintedView(Theme.palette.chatPanelAccent.nsColor)
    private let knob = Knob()
    private var dots: [PaintedView] = []
    private static let thumb: CGFloat = 28, bar: CGFloat = 24
    override var isFlipped: Bool { true }

    private final class Knob: PaintedView {
        init() { super.init(.white); radius = EffortSlider.thumb / 2 }
        override func updateLayer() {
            super.updateLayer()
            layer?.shadowColor = NSColor.black.cgColor
            layer?.shadowOpacity = 0.14
            layer?.shadowRadius = 2
            layer?.shadowOffset = CGSize(width: 0, height: 1)
        }
    }

    init() {
        super.init(frame: .zero)
        for view in [track, run] { view.radius = Self.bar / 2; addSubview(view) }
        addSubview(knob)
        setAccessibilityElement(true)
        setAccessibilityRole(.slider)
        setAccessibilityLabel(String(localized: "Reasoning effort"))
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: Self.thumb) }

    func show(count: Int, index: Int, enabled: Bool) {
        let moves = window != nil && count == self.count && index != self.index
        if count != self.count {
            dots.forEach { $0.removeFromSuperview() }
            dots = (0..<count).map { _ in
                let dot = PaintedView()
                dot.radius = 2
                addSubview(dot, positioned: .below, relativeTo: knob)
                return dot
            }
        }
        (self.count, self.index, self.enabled) = (count, index, enabled)
        alphaValue = enabled ? 1 : 0.64
        setAccessibilityEnabled(enabled)
        setAccessibilityValue("\(index + 1) of \(count)")
        place(animated: moves)
    }

    private var inner: CGFloat { max(bounds.width - Self.thumb, 0) }
    /// The thumb's left edge at `stop`.
    private func left(of stop: Int) -> CGFloat { count > 1 ? inner * CGFloat(stop) / CGFloat(count - 1) : 0 }
    private func nearest(_ x: CGFloat) -> Int {
        guard count > 1, inner > 0 else { return 0 }
        return min(max(Int(((x - Self.thumb / 2) / inner * CGFloat(count - 1)).rounded()), 0), count - 1)
    }

    private var moving = false
    override func layout() { super.layout(); if !moving { place(animated: false) } }
    private func place(animated: Bool) {
        let at = dragging ?? index, x = left(of: at), y = (Self.thumb - Self.bar) / 2
        track.frame = NSRect(x: 0, y: y, width: bounds.width, height: Self.bar)
        for (stop, dot) in dots.enumerated() {
            dot.frame = NSRect(x: left(of: stop) + Self.thumb / 2 - 2, y: Self.thumb / 2 - 2, width: 4, height: 4)
            dot.color = stop <= at ? NSColor.white.withAlphaComponent(0.75) : Theme.palette.chatPanelText.nsColor.faded(0.35)
        }
        let fill = NSRect(x: 0, y: y, width: x + Self.thumb, height: Self.bar), thumb = NSRect(x: x, y: 0, width: Self.thumb, height: Self.thumb)
        guard animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            run.frame = fill
            knob.frame = thumb
            return
        }
        moving = true
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.2
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.3, 1.1)
            run.animator().frame = fill
            knob.animator().frame = thumb
        } completionHandler: { MainActor.assumeIsolated { self.moving = false; self.needsLayout = true } }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    /// Never the window's to drag by.
    override var mouseDownCanMoveWindow: Bool { false }
    override func mouseDown(with event: NSEvent) { drag(event) }
    override func mouseDragged(with event: NSEvent) { drag(event) }
    private func drag(_ event: NSEvent) {
        guard enabled else { return }
        let next = nearest(convert(event.locationInWindow, from: nil).x)
        if next != dragging { dragging = next; place(animated: true) }
    }
    override func mouseUp(with event: NSEvent) {
        guard enabled, dragging != nil else { return }
        let stop = nearest(convert(event.locationInWindow, from: nil).x)
        dragging = nil
        if stop != index { landed(stop) } else { place(animated: true) }
    }
    override func accessibilityPerformIncrement() -> Bool { step(1) }
    override func accessibilityPerformDecrement() -> Bool { step(-1) }
    private func step(_ by: Int) -> Bool {
        guard enabled, (0..<count).contains(index + by) else { return false }
        landed(index + by)
        return true
    }
}

extension AgentModelPanel {
    /// The panel over a chat's own models: every agent the chat may still go on with, or the one it is
    /// with, and the current model's effort, speed, thinking and context.
    static func chat(_ composer: ChatPageComposer, done: @escaping () -> Void) -> AgentModelPanel {
        func agent(_ provider: String) -> SessionAgent? { AgentDrivers.of(chatProvider: provider).flatMap { SessionAgent(rawValue: $0.cli) } }
        func shown() -> Shown {
            guard let model = composer.model else { return Shown(agents: [], currentAgent: .shell) }
            let agents = model.agents.compactMap { listed -> Agent? in
                guard let mark = agent(listed.provider) else { return nil }
                var catalog = AgentCatalog()
                catalog.models = listed.models.map { model in
                    AgentCatalog.Model(id: model.slug, alias: model.slug, name: model.name, efforts: model.levels.map { .init(id: $0.value, name: $0.label) },
                                       defaultEffort: model.defaultEffort)
                }
                return .init(agent: mark, catalog: listed.models.isEmpty ? nil : catalog, loading: listed.loading)
            }
            return Shown(agents: agents, currentAgent: agent(model.provider) ?? agents.first?.agent ?? .shell,
                         current: AgentSelection(model: model.model, effort: model.traits.effort), traits: AgentModelTraits(model.traits))
        }
        composer.modelsOpened()
        return AgentModelPanel(shown: shown, actions: Actions(
            isCurrent: { picked, selection in
                let now = shown()
                return picked == now.currentAgent && selection.model == now.current?.model && (selection.effort == nil || selection.effort == now.current?.effort)
            },
            // A tab only shows its models: the chat goes on with an agent once one of them is picked.
            choose: { agent, selection in if let selection { composer.choose(agent, selection) } },
            effort: composer.setEffort, fastMode: composer.setFastMode, thinking: composer.setThinking, context: composer.setContext, reset: composer.resetTraits),
            dismiss: done)
    }

    /// The panel over a new chat's agents, a pane's and New Task's: a tab per chat agent and the chosen one's models
    /// under its tab, the ones Synara's page would list (`NewChatViewModel.loadModels`). A tab click picks that agent.
    static func newChat(_ model: NewChatViewModel, done: @escaping () -> Void) -> AgentModelPanel {
        func shown() -> Shown {
            let agents = model.agents.compactMap { agent -> Agent? in
                guard let mark = SessionAgent(rawValue: agent.cli) else { return nil }
                let chosen = agent.cli == model.agent
                var catalog: AgentCatalog?
                if chosen, !model.models.isEmpty {
                    var listed = AgentCatalog()
                    listed.models = model.models.map { option in
                        let ladder = model.ladders[option.slug]
                        return AgentCatalog.Model(id: option.slug, alias: option.slug, name: option.title,
                                                  efforts: ladder?.levels.map { .init(id: $0.value, name: $0.label) } ?? [], defaultEffort: ladder?.defaultEffort)
                    }
                    catalog = listed
                }
                // Another agent's models are read once it is picked; its tab says so until then.
                return .init(agent: mark, catalog: catalog, loading: chosen ? model.loadingModels : agent.usable,
                             unavailable: agent.usable ? nil : agent.note ?? String(localized: "Not available"))
            }
            return Shown(agents: agents, currentAgent: SessionAgent(rawValue: model.agent ?? "") ?? agents.first?.agent ?? .shell,
                         current: model.model.map { AgentSelection(model: $0, effort: nil) }, traits: model.traits.map(AgentModelTraits.init))
        }
        return AgentModelPanel(shown: shown, actions: Actions(
            isCurrent: { agent, selection in
                agent.rawValue == model.agent && selection.model == model.model && (selection.effort == nil || selection.effort == model.traits?.effort)
            },
            chooseAgent: { model.agent = $0.rawValue },
            choose: { agent, selection in
                model.agent = agent.rawValue
                model.model = selection?.model
                // A preset's effort comes with it; a model row's is the one carried.
                if let effort = selection?.effort { Task { await model.setEffort(effort) } }
            },
            effort: { value in Task { await model.setEffort(value) } },
            fastMode: { on in Task { await model.setTrait(["fastMode": .bool(on)]) } },
            thinking: { on in Task { await model.setTrait(["thinking": .bool(on)]) } },
            context: { value in Task { await model.setContext(value) } },
            reset: { Task { await model.resetTraits() } }), dismiss: done)
    }

    /// The panel over what a session starts with: a tab per agent and a plain shell, the chosen agent's models under its
    /// tab, and the CLI's own default on offer.
    static func newSession(_ model: ProjectComposerModel, done: @escaping () -> Void) -> AgentModelPanel {
        // A read that failed is tried again when the chooser opens.
        model.loadCatalog()
        return AgentModelPanel(offersDefault: true, shown: {
            // Every agent the app has a driver for, then a plain shell.
            let agents = (SessionAgent.allCases.filter { $0 != .shell } + [.shell]).map {
                Agent(agent: $0, catalog: model.catalogs[$0.rawValue], loading: model.loadingCatalogs.contains($0.rawValue))
            }
            return Shown(agents: agents, currentAgent: model.agent, current: model.model.map { AgentSelection(model: $0.id, effort: model.effort) },
                         traits: model.model.map { AgentModelTraits(model: $0, effort: model.effort) })
        }, actions: Actions(
            accountPickers: model.accountPickers,
            isCurrent: { agent, selection in
                agent == model.agent && model.model?.id == model.catalog?.model(selection.model)?.id && model.effort == selection.effort
            },
            chooseAgent: { model.select($0) },
            choose: { agent, selection in
                model.select(agent)
                if let selection { model.chooseModel(selection.model); model.chooseEffort(selection.effort) } else { model.chooseModel(nil) }
            },
            effort: { model.chooseEffort($0) }, reset: { model.chooseEffort(nil) }), dismiss: done)
    }

    /// The panel over a running session's agent, whose presets' shortcuts are edited from the ★ tab.
    static func session(_ workspace: SessionWorkspaceViewModel, agent: SessionAgent, done: @escaping () -> Void) -> AgentModelPanel {
        func listed() -> AgentCatalog.Model? { workspace.agentSelection.flatMap { workspace.agentCatalog.model($0.model) } }
        var pickers: [AccountProvider: SessionAccountPicker] = [:]
        if let provider = agent.driver?.accountProvider, let session = workspace.session {
            pickers[provider] = SessionAccountPicker(provider, task: session.id, usage: workspace.accountUsage[provider])
        }
        return AgentModelPanel(editsShortcuts: true, shown: {
            let running = workspace.agentSelection
            return Shown(agents: [.init(agent: agent, catalog: workspace.agentCatalog)], currentAgent: agent, current: running,
                         canChoose: workspace.canSendAgentCommand, traits: listed().map { AgentModelTraits(model: $0, effort: running?.effort) })
        }, actions: Actions(
            accountPickers: pickers,
            isCurrent: { _, selection in workspace.isRunning(selection) },
            choose: { _, selection in if let selection { workspace.switchAgent(to: selection) } },
            effort: { level in if let model = listed() { workspace.switchAgent(to: AgentSelection(model: model.id, effort: level)) } },
            reset: { if let model = listed() { workspace.switchAgent(to: AgentSelection(model: model.id, effort: model.defaultEffort)) } }), dismiss: done)
    }
}
