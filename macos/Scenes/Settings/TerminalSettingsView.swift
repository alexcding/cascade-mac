import AppKit

/// Font, rendering, theme and text bindings for the OpenCode surface.
@MainActor enum TerminalSettings {
    static func sections(fonts: FontSettingsViewModel, shell: ShellStore) -> [FormSection] {
        [SettingsPreview.section("terminal", label: String(localized: "Terminal theme preview")) { dark in
            sample(.resolved(dark ? shell.terminalDarkTheme : shell.terminalLightTheme, dark: dark), style: shell.terminalStyle)
        },
         FontSettings.section(.term, model: fonts, shell: shell),
         // Defaults match the original Cascade themes.
         ThemeSettings.section("terminal", names: { _ in TerminalStyle.themeNames }, chosen: { $0 ? shell.terminalDarkTheme : shell.terminalLightTheme }) { [weak shell] dark, name in
             if dark { shell?.setTerminalTheme(dark: name) } else { shell?.setTerminalTheme(light: name) }
         },
         rendering(shell), TerminalKeybindsSection(shell: shell), .problem({ shell.settingsError })]
    }

    private static func rendering(_ shell: ShellStore) -> FormSection {
        let thicker = Checkbox("") { [weak shell] in shell?.setTerminalFontThicken($0) }
        thicker.describe(String(localized: "Thicker text"), identifier: "settings-terminal-thicken")
        let strength = DefaultSlider(TerminalStyle.thickenStrengthRange, standard: TerminalStyle.defaultThickenStrength, label: String(localized: "Weight adjustment: \(TerminalStyle.defaultThickenStrength)"),
                                     identifier: "settings-terminal-thicken-strength") { [weak shell] in shell?.setTerminalFontThickenStrength($0) }
        let weight = FormRow("", about: String(localized: "Available weights depend on the font. The default font has regular and bold."), [strength], wide: true)
        let section = FormSection(String(localized: "Rendering"), rows: [
            FormRow(String(localized: "Thicker text"), about: String(localized: "Make terminal text thicker. Turn off for thinner strokes."), [thicker]), weight])
        section.follow { [weak section] in
            thicker.state = shell.terminalFontThicken ? .on : .off
            section?.hide(weight, !shell.terminalFontThicken)
            strength.value = shell.terminalFontThickenStrength
            weight.title.stringValue = String(localized: "Weight adjustment: \(shell.terminalFontThickenStrength)")
        }
        return section
    }

    /// A short shell session. nil is the foreground; a number is an ANSI palette index.
    private static let lines: [[(String, Int?)]] = [
        [("~/Workspace/cascade", 4), (" on ", nil), ("main", 5), (" ✔", 2)],
        [("❯ ", 2), ("git status --short", nil)],
        [(" M ", 1), ("macos/Theme/CodeThemes.swift", nil)],
        [("?? ", 3), ("macos/Scenes/Settings/SettingsPreview.swift", nil)],
        [("❯ ", 2), ("cargo test", nil)],
        [("test result: ", nil), ("ok", 10), (". 42 passed; ", nil), ("0 failed", 8)],
    ]
    private static func sample(_ theme: TerminalColors, style: TerminalStyle) -> SettingsPreview.Sample {
        func color(_ hex: String) -> NSColor { CodeTheme.color(UInt32(hex.trimmingCharacters(in: CharacterSet(charactersIn: "#")), radix: 16) ?? 0) }
        // The face choices of the bundled regular/bold pair, and the intermediate weights available in SF Mono.
        let weight = style.renderWeight
        let drawn: NSFont.Weight = style.renderFamily == "JetBrains Mono" ? (weight > 500 ? .bold : .regular)
            : weight > 600 ? .bold : weight > 500 ? .semibold : weight > 400 ? .medium : .regular
        return .init(text: SettingsPreview.text(lines, font: style.font.sampleFont(drawn)) { color($0.map { theme.palette[$0] } ?? theme.foreground) },
                     background: color(theme.background), swatches: theme.palette.prefix(16).map(color))
    }
}

// MARK: - Keybindings

/// Each row commits on Return so unfinished bindings stay local. A row keeps its field across removals, so focus and bindings never
/// point at a neighbour after a delete.
final class TerminalKeybindsSection: FormSection {
    private let shell: ShellStore
    private var lines: [(row: NSView, field: LineField)] = []
    private let foot: NSStackView
    private let reset: PressButton
    private let add: PressButton

    init(shell: ShellStore) {
        self.shell = shell
        add = PressButton(String(localized: "Add Keybind"), press: {}).named("settings-terminal-keybind-add")
        reset = PressButton(String(localized: "Reset to Defaults")) { [weak shell] in _ = shell?.setTerminalKeybinds(TerminalStyle.defaultKeybinds) }
        foot = NSStackView.bar([add], [reset])
        super.init(String(localized: "Keybindings"),
                   footer: NSTextField.row(String(localized: "Enter modifiers and a key followed by “=text:” and the text to send. Use `\\x1b` for Escape. The defaults make Shift+Return insert a newline and Shift+Delete clear the line. Press Return to save a row.").replacingOccurrences(of: "`", with: ""),
                                           font: .preferredFont(forTextStyle: .subheadline), color: .secondaryLabelColor))
        add.press = { [unowned self] in
            lines.append(line(""))
            arrange()
            window?.makeFirstResponder(lines.last?.field)
        }
        follow { [weak self] in self?.read() }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// An external change (sync, reset) replaces the rows; a blank row being typed survives.
    private func read() {
        let bound = shell.terminalKeybinds
        reset.isEnabled = bound != TerminalStyle.defaultKeybinds
        if lines.isEmpty || lines.map(\.field.text).filter({ !$0.isEmpty }) != bound { lines = bound.map(line) }
        arrange()
    }
    private func arrange() { set(lines.map(\.row) + [foot]) }

    private func line(_ text: String) -> (row: NSView, field: LineField) {
        let field = LineField("key=action", identifier: "settings-terminal-keybind-\(UUID().uuidString)")
        field.text = text
        field.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        field.submitted = { [unowned self] in commit() }
        let remove = GlyphButton("minus.circle", size: 13, weight: .regular, side: 20, label: String(localized: "Remove keybind")) { [unowned self, unowned field] in
            lines.removeAll { $0.field === field }
            commit()
        }
        remove.contentTintColor = .secondaryLabelColor
        let row = NSStackView(views: [field, remove])
        row.orientation = .horizontal
        row.spacing = 8
        return (row, field)
    }

    /// Saves every row; blank rows are dropped. When the store refuses a malformed row it shows
    /// the reason in the section's error line; the rows reload from what is actually bound so
    /// the list never disagrees with the terminal, and the malformed rows stay at the end to fix.
    private func commit() {
        lines.removeAll { $0.field.text.trimmingCharacters(in: .whitespaces).isEmpty }
        if !shell.setTerminalKeybinds(lines.map(\.field.text)) {
            let broken = lines.filter { TerminalStyle.keybindProblem($0.field.text) != nil }
            lines = shell.terminalKeybinds.map(line) + broken
        }
        arrange()
    }
}
