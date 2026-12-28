import AppKit

/// Settings → Text Editor: the code font, the colour theme and the preview of the file editor.
/// Ordered as Terminal is: preview, font, theme, then what only this surface has.
@MainActor enum EditorSettings {
    static func sections(fonts: FontSettingsViewModel, icons: FileIconSettingsViewModel, shell: ShellStore) -> [FormSection] {
        [SettingsPreview.section("editor", label: String(localized: "Code theme preview")) { dark in
            let theme = shell.editorStyle.theme(dark: dark)
            return .init(text: SettingsPreview.text(lines, font: shell.font(.diff).sampleFont()) { CodeTheme.color(theme[keyPath: $0]) },
                         background: theme.background.map(CodeTheme.color) ?? .textBackgroundColor)
        },
         FontSettings.section(.diff, model: fonts, shell: shell),
         // Default is the app's own syntax colours.
         ThemeSettings.section("editor", names: CodeTheme.names, chosen: { $0 ? shell.editorStyle.darkTheme : shell.editorStyle.lightTheme }) { [weak shell] dark, name in
             if dark { shell?.setEditorTheme(dark: name) } else { shell?.setEditorTheme(light: name) }
         },
         FileIconSettings.section(icons, shell: shell), .problem({ shell.settingsError })]
    }

    /// A few lines of code coloured by hand: the sample has to show every token a theme defines, and
    /// must not wait on a parser.
    private static let lines: [[(String, KeyPath<CodeTheme, UInt32>)]] = [
        [("// Greets every reviewer once.", \.comment)],
        [("struct", \.keyword), (" ", \.text), ("Greeter", \.type), (" {", \.text)],
        [("    ", \.text), ("let", \.keyword), (" limit = ", \.text), ("42", \.number)],
        [("    ", \.text), ("func", \.keyword), (" ", \.text), ("greet", \.function), ("(_ name: ", \.text), ("String", \.type), (") -> ", \.text), ("String", \.type), (" {", \.text)],
        [("        ", \.text), ("return", \.keyword), (" ", \.text), ("\"Hello, \\(name) 👋\"", \.string)],
        [("    }", \.text)],
        [("}", \.text)],
    ]
}
