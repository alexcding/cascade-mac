import AppKit

/// The presets as a table: model, effort, shortcut; reached from the model panel's ★ tab and Settings → Shortcuts. It is as tall as
/// its rows.
final class AgentPresetEditor: NSView {
    private final class Line: NSStackView {
        let model: ChoiceButton<String>, effort: ChoiceButton<String>, shortcut: ShortcutRecorder, remove: GlyphButton
        init(model: ChoiceButton<String>, effort: ChoiceButton<String>, shortcut: ShortcutRecorder, remove: GlyphButton) {
            (self.model, self.effort, self.shortcut, self.remove) = (model, effort, shortcut, remove)
            super.init(frame: .zero)
            orientation = .horizontal
            spacing = 8
            [model, effort, shortcut, remove].forEach(addArrangedSubview)
            for (picker, width) in [(model, 150.0), (effort, 110.0)] { picker.widthAnchor.constraint(equalToConstant: width).isActive = true }
        }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    }

    private var catalog: AgentCatalog
    private var presets: [AgentPreset]
    private let changed: ([AgentPreset]) -> Void
    private let stack = FormStack(width: 440, inset: 14, spacing: 10)
    private let list = NSStackView()
    private let add = PressButton(String(localized: "Add Preset"), press: {})
    private let note = NSTextField.caption()
    private var lines: [String: Line] = [:]

    init(catalog: AgentCatalog, presets: [AgentPreset], changed: @escaping ([AgentPreset]) -> Void) {
        self.catalog = catalog
        self.presets = presets
        self.changed = changed
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 10
        add.image = NSImage(systemSymbolName: "plus", accessibilityDescription: nil)
        add.imagePosition = .imageLeading
        add.imageHugsTitle = true
        add.press = { [unowned self] in
            guard let first = self.catalog.models.first else { return }
            set(self.presets + [AgentPreset(selection: AgentSelection(model: first.id, effort: first.defaultEffort))])
        }
        stack.add(list)
        stack.row([add])
        stack.add(note)
        addSubview(stack)
        NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
                                     stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor)])
        reject(nil)
        draw()
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(catalog: AgentCatalog, presets: [AgentPreset]) {
        guard catalog != self.catalog || presets != self.presets else { return }
        self.catalog = catalog
        self.presets = presets
        draw()
    }

    private func draw() {
        lines = lines.filter { id, _ in presets.contains { $0.id == id } }
        let shown = presets.map { preset in
            let line = lines[preset.id] ?? make(preset.id), chosen = catalog.model(preset.selection.model), efforts = chosen?.efforts ?? []
            lines[preset.id] = line
            line.model.show(catalog.models.map { ($0.id, $0.name) }, selection: chosen?.id ?? preset.selection.model)
            // No level at all is the CLI's own default.
            line.effort.show((efforts.isEmpty ? [] : [("", String(localized: "Default"))]) + efforts.map { ($0.id, $0.name) }, selection: preset.selection.effort ?? "")
            line.effort.isEnabled = !efforts.isEmpty
            line.shortcut.shortcut = preset.shortcut
            line.remove.isEnabled = presets.count != 1
            return line
        }
        if !shown.elementsEqual(list.arrangedSubviews, by: ===) {
            for old in list.arrangedSubviews where !shown.contains(where: { $0 === old }) { old.removeFromSuperview() }
            for (place, line) in shown.enumerated() { list.insertArrangedSubview(line, at: place) }
        }
        list.isHidden = shown.isEmpty
        add.isEnabled = !catalog.models.isEmpty
    }
    private func make(_ id: String) -> Line {
        let remove = GlyphButton("minus.circle", size: 13, weight: .regular, side: 20, label: String(localized: "Remove Preset")) { [unowned self] in set(presets.filter { $0.id != id }) }
        return Line(model: ChoiceButton(label: String(localized: "Model")) { [unowned self] in select($0, for: id) },
                    effort: ChoiceButton(label: String(localized: "Effort")) { [unowned self] effort in change(id) { $0.selection.effort = effort.isEmpty ? nil : effort } },
                    shortcut: ShortcutRecorder(conflict: { ShortcutRegistry.shared.conflict($0) }, rejected: { [unowned self] in reject($0) }) { [unowned self] in assign($0, to: id) },
                    remove: remove)
    }
    private func reject(_ reason: String?) {
        note.stringValue = reason ?? String(localized: "A shortcut needs ⌘, so it never takes a key from the CLI. It works while this window is in front; one a menu command holds is refused.")
        note.textColor = reason == nil ? Theme.palette.textSecondary.nsColor : Theme.palette.danger.nsColor
    }

    private func set(_ next: [AgentPreset]) {
        presets = next
        draw()
        changed(next)
    }
    private func change(_ id: String, _ edit: (inout AgentPreset) -> Void) {
        var value = presets
        guard let index = value.firstIndex(where: { $0.id == id }) else { return }
        edit(&value[index])
        set(value)
    }
    /// A model brings its own effort levels, so the effort follows when the old one is not among them.
    private func select(_ model: String, for id: String) {
        guard let chosen = catalog.model(model) else { return }
        change(id) { preset in
            preset.selection.model = chosen.id
            if !chosen.efforts.contains(where: { $0.id == preset.selection.effort }) { preset.selection.effort = chosen.defaultEffort }
        }
    }
    /// One shortcut, one preset: giving it to this one takes it from whichever had it.
    private func assign(_ shortcut: AgentShortcut?, to id: String) {
        var value = presets
        for index in value.indices where value[index].id != id && shortcut != nil && value[index].shortcut == shortcut { value[index].shortcut = nil }
        if let index = value.firstIndex(where: { $0.id == id }) { value[index].shortcut = shortcut }
        set(value)
    }
}
