import SwiftUI

/// Font, rendering, theme and text bindings for the OpenCode surface.
struct TerminalSettingsView: View {
    let fonts: FontSettingsViewModel
    let shell: ShellStore

    var body: some View {
        SettingsPreviewSection(identifier: "terminal") { dark in
            TerminalThemeSample(theme: .resolved(dark ? shell.terminalDarkTheme : shell.terminalLightTheme, dark: dark),
                                style: shell.terminalStyle)
        }
        FontSettingsView(model: fonts, shell: shell, kinds: [.term])
        theme
        rendering
        TerminalKeybindsSection(shell: shell)
        if let error = shell.settingsError {
            Section { Text(error).foregroundStyle(Theme.danger) }
        }
    }

    // MARK: - Rendering

    @ViewBuilder private var rendering: some View {
        Section("Rendering") {
            SettingsRow(title: String(localized: "Thicker text"),
                        caption: String(localized: "Make terminal text thicker. Turn off for thinner strokes.")) {
                Toggle("Thicker text", isOn: Binding(get: { shell.terminalFontThicken }, set: shell.setTerminalFontThicken))
                    .labelsHidden().accessibilityIdentifier("settings-terminal-thicken")
            }
            if shell.terminalFontThicken {
                LabeledContent {
                    VStack(spacing: 1) {
                        Slider(value: Binding(get: { Double(shell.terminalFontThickenStrength) },
                                              set: { shell.setTerminalFontThickenStrength(Int($0.rounded())) }),
                               in: Double(TerminalStyle.thickenStrengthRange.lowerBound)...Double(TerminalStyle.thickenStrengthRange.upperBound),
                               step: 1)
                            .accessibilityIdentifier("settings-terminal-thicken-strength")
                            .accessibilityValue("\(shell.terminalFontThickenStrength), default \(TerminalStyle.defaultThickenStrength)")
                        SliderDefaultMarker(value: Double(TerminalStyle.defaultThickenStrength),
                                            range: Double(TerminalStyle.thickenStrengthRange.lowerBound)...Double(TerminalStyle.thickenStrengthRange.upperBound))
                    }
                } label: {
                    Text("Weight adjustment: \(shell.terminalFontThickenStrength)")
                    Text("Available weights depend on the font. The default font has regular and bold.")
                }
            }
        }
    }

    // MARK: - Theme

    /// One theme per appearance, so the terminal follows the app between light and dark the same
    /// way the rest of the window does. Defaults match the original Cascade themes.
    @ViewBuilder private var theme: some View {
        Section("Theme") {
            themeRow(title: String(localized: "Dark"), identifier: "dark", selection: shell.terminalDarkTheme) { shell.setTerminalTheme(dark: $0) }
            themeRow(title: String(localized: "Light"), identifier: "light", selection: shell.terminalLightTheme) { shell.setTerminalTheme(light: $0) }
        }
    }

    @ViewBuilder
    private func themeRow(title: String, identifier: String, selection: String,
                          set: @escaping (String) -> Void) -> some View {
        SettingsRow(title: title) {
            Picker(title, selection: Binding(get: { selection }, set: set)) {
                Text("Default").tag("")
                ForEach(TerminalStyle.themeNames, id: \.self) { Text($0).tag($0) }
            }
            .labelsHidden().accessibilityIdentifier("settings-terminal-theme-\(identifier)")
        }
    }
}

// MARK: - Keybindings

/// Each row commits on Return so unfinished bindings stay local.
struct TerminalKeybindsSection: View {
    let shell: ShellStore

    /// One row of the editor. Identity is stable across removals so focus and bindings never
    /// point at a neighbour after a delete.
    private struct Row: Identifiable, Equatable {
        let id = UUID()
        var text: String
    }

    @State private var rows: [Row] = []
    @FocusState private var focused: Row.ID?

    var body: some View {
        Section {
            ForEach($rows) { $row in
                HStack(spacing: 8) {
                    TextField("key=action", text: $row.text)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.body, design: .monospaced))
                        .focused($focused, equals: row.id)
                        .onSubmit(commit)
                        .accessibilityIdentifier("settings-terminal-keybind-\(row.id.uuidString)")
                    Button {
                        rows.removeAll { $0.id == row.id }
                        commit()
                    } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Remove keybind")
                }
            }
            HStack {
                Button("Add Keybind") {
                    let row = Row(text: "")
                    rows.append(row)
                    focused = row.id
                }
                .accessibilityIdentifier("settings-terminal-keybind-add")
                Spacer()
                Button("Reset to Defaults") { shell.setTerminalKeybinds(TerminalStyle.defaultKeybinds) }
                    .disabled(shell.terminalKeybinds == TerminalStyle.defaultKeybinds)
            }
        } header: {
            Text("Keybindings")
        } footer: {
            Text("Enter modifiers and a key followed by “=text:” and the text to send. Use `\\x1b` for Escape. The defaults make Shift+Return insert a newline and Shift+Delete clear the line. Press Return to save a row.")
        }
        .onAppear { rows = shell.terminalKeybinds.map { Row(text: $0) } }
        .onChange(of: shell.terminalKeybinds) { _, next in
            // An external change (sync, reset) replaces the rows; a blank row being typed survives.
            if rows.map(\.text).filter({ !$0.isEmpty }) != next { rows = next.map { Row(text: $0) } }
        }
    }

    /// Saves every row; blank rows are dropped. When the store refuses a malformed row it shows
    /// the reason in the section's error line; the rows reload from what is actually bound so
    /// the list never disagrees with the terminal, and the malformed rows stay at the end to fix.
    private func commit() {
        rows.removeAll { $0.text.trimmingCharacters(in: .whitespaces).isEmpty }
        if !shell.setTerminalKeybinds(rows.map(\.text)) {
            let broken = rows.filter { TerminalStyle.keybindProblem($0.text) != nil }
            rows = shell.terminalKeybinds.map { Row(text: $0) } + broken
        }
    }
}

/// A short shell session drawn in the selected theme.
private struct TerminalThemeSample: View {
    let theme: TerminalColors
    let style: TerminalStyle

    // The sample is SwiftUI text. Match the face choices of the bundled
    // regular/bold pair and the intermediate weights available in SF Mono.
    private var sampleWeight: Font.Weight {
        let weight = style.renderWeight
        if style.renderFamily == "JetBrains Mono" { return weight > 500 ? .bold : .regular }
        if weight > 600 { return .bold }
        if weight > 500 { return .semibold }
        return weight > 400 ? .medium : .regular
    }

    /// nil is the foreground; a number is an ANSI palette index.
    private static let lines: [[(String, Int?)]] = [
        [("~/Workspace/cascade", 4), (" on ", nil), ("main", 5), (" ✔", 2)],
        [("❯ ", 2), ("git status --short", nil)],
        [(" M ", 1), ("macos/Theme/CodeThemes.swift", nil)],
        [("?? ", 3), ("macos/Scenes/Settings/SettingsPreview.swift", nil)],
        [("❯ ", 2), ("cargo test", nil)],
        [("test result: ", nil), ("ok", 10), (". 42 passed; ", nil), ("0 failed", 8)],
    ]

    private static func color(_ hex: String) -> Color {
        let value = UInt32(hex.trimmingCharacters(in: CharacterSet(charactersIn: "#")), radix: 16) ?? 0
        return Color(nsColor: CodeTheme.color(value))
    }

    private var sample: AttributedString {
        let foreground = Self.color(theme.foreground)
        var result = AttributedString()
        for (index, line) in Self.lines.enumerated() {
            for (text, slot) in line {
                var part = AttributedString(text)
                part.foregroundColor = slot.map { Self.color(theme.palette[$0]) } ?? foreground
                result += part
            }
            if index < Self.lines.count - 1 { result += AttributedString("\n") }
        }
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(sample).font(style.font.sampleFont.weight(sampleWeight)).lineSpacing(CGFloat(style.font.size) * 0.2)
            HStack(spacing: 3) {
                ForEach(0..<16, id: \.self) { index in
                    RoundedRectangle(cornerRadius: 3).fill(Self.color(theme.palette[index])).frame(width: 16, height: 10)
                }
            }
            .accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Self.color(theme.background))
        .accessibilityLabel("Terminal theme preview")
        .accessibilityIdentifier("settings-terminal-preview")
    }
}
