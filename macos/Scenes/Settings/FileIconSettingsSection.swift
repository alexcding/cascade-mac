import AppKit

/// Settings → Text Editor → File Icons: which installed VS Code icon theme draws files, and a
/// field that installs one from a link.
@MainActor enum FileIconSettings {
    static func section(_ model: FileIconSettingsViewModel, shell: ShellStore) -> FormSection {
        let theme = ChoiceButton<String>(label: String(localized: "Icon theme"), identifier: "settings-file-icon-theme", quiet: true) { model.choose($0, selection: shell) }
        let remove = PressButton(String(localized: "Remove")) { Task { await model.removeSelected(selection: shell) } }.named("settings-file-icon-remove")
        let link = LineField(String(localized: "VS Code Marketplace or Open VSX link"), label: String(localized: "Install"), identifier: "settings-file-icon-link") { model.link = $0 }.bare()
        link.submitted = { Task { await model.install(selection: shell) } }
        let install = PressButton(String(localized: "Install")) { Task { await model.install(selection: shell) } }.named("settings-file-icon-install")
        let spinner = NSProgressIndicator.small(), step = NSTextField.line(color: Theme.palette.textSecondary.nsColor), working = NSStackView.bar([spinner, step])
        let problem = NSTextField.problem(), preview = FileIconPreview()
        let footer = NSTextField.row(String(localized: "Cascade comes with vscode-icons. Others install from Open VSX; themes only on the VS Code Marketplace, and themes that draw their icons with a font, are not supported."),
                                     font: .preferredFont(forTextStyle: .subheadline), color: .secondaryLabelColor)
        let section = FormSection(String(localized: "File Icons"), footer: footer, rows: [
            FormRow(String(localized: "Icon theme"), [theme, remove]), preview, FormRow(String(localized: "Install"), [link, install], wide: true), working, problem])
        section.follow { [weak section] in
            let chosen = shell.fileIconTheme, busy = model.working != nil, installed = model.themes.contains { $0.id == chosen }
            var choices = [(value: "", title: String(localized: "None"))] + model.themes.map { (value: $0.id, title: $0.label) }
            if !chosen.isEmpty && !installed { choices.append((chosen, String(localized: "Not installed"))) }
            theme.show(choices, selection: chosen)
            theme.isEnabled = !busy
            remove.isHidden = !installed
            remove.isEnabled = !busy
            link.text = model.link
            install.isEnabled = !busy && !model.link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            section?.hide(working, !busy)
            spinner.turn(busy)
            step.stringValue = model.working ?? ""
            section?.say(problem, busy ? nil : model.error ?? model.themeError)
        }
        return section
    }
}

/// Common files as the chosen theme draws them, or as the app draws them with none.
private final class FileIconPreview: NSStackView {
    private static let names = [
        ["Package.swift", "main.rs", "index.ts", "App.tsx"],
        ["package.json", "Cargo.toml", "README.md", "Dockerfile"],
        [".gitignore", "Info.plist", "styles.css", "icon.png"],
    ]
    private var icons: [(name: String, view: NSImageView)] = []
    private var observing: Observing?

    init() {
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 8
        edgeInsets = NSEdgeInsets(top: 4, left: 0, bottom: 4, right: 0)
        setAccessibilityIdentifier("settings-file-icon-preview")
        for names in Self.names {
            let row = NSStackView(views: names.map { name in
                let icon = NSImageView()
                icon.imageScaling = .scaleProportionallyUpOrDown
                icon.setAccessibilityElement(false)
                NSLayoutConstraint.activate([icon.widthAnchor.constraint(equalToConstant: 16), icon.heightAnchor.constraint(equalToConstant: 16)])
                icons.append((name, icon))
                return NSStackView.bar([icon, NSTextField.line(name, font: .preferredFont(forTextStyle: .callout), cut: .byTruncatingMiddle)], spacing: 6)
            })
            row.orientation = .horizontal
            row.distribution = .fillEqually
            row.spacing = 8
            addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
        }
        observing = Observing { [weak self] in self?.draw() }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    isolated deinit { observing?.end() }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); draw() }

    private func draw() {
        let light = !effectiveAppearance.isDark, plain = NSImage(systemSymbolName: "doc.text", accessibilityDescription: nil)
        for (name, view) in icons {
            view.image = FileIconStore.shared.image(forFile: name, light: light) ?? plain
            view.contentTintColor = Theme.palette.textTertiary.nsColor
        }
    }
}
