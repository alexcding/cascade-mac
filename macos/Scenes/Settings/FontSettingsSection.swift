import AppKit

/// One section per font kind, so a family and its size read as one group instead of two rows
/// that happen to sit near each other.
///
/// The two kinds live in different tabs — the code font under Text Editor, the terminal font under
/// Terminal — so the caller says which to draw. Each tab draws its own themed sample above.
@MainActor enum FontSettings {
    static func section(_ kind: CodeFontKind, model: FontSettingsViewModel, shell: ShellStore) -> FormSection {
        let family = ChoiceButton<String>(label: kind.rowTitle, identifier: "settings-\(kind.rawValue)-font-family", quiet: true) { [weak shell] in shell?.setFont(kind, family: $0) }
        let size = DefaultSlider(CodeFontKind.sizeRange, standard: kind.defaultSize, label: String(localized: "\(kind.title) size: \(kind.defaultSize)"),
                                 identifier: "settings-\(kind.rawValue)-font-size") { [weak shell] in shell?.setFont(kind, size: $0) }
        // AppViewModel.fontTarget hard-returns the kind belonging to whichever
        // Settings tab is showing, so Actual Size resets the slider in view.
        size.toolTip = String(localized: "Default size: \(kind.defaultSize). Choose View → Actual Size to reset.")
        let sizes = FormRow("", [size], wide: true)
        let section = FormSection(kind.rowTitle, rows: [FormRow(String(localized: "Font"), [family]), sizes])
        section.follow {
            let font = shell.font(kind)
            var choices = [(value: "", title: String(localized: "Default"))] + model.families.map { (value: $0, title: $0) }
            if !choices.contains(where: { $0.value == font.family }) { choices.append((font.family, String(localized: "\(font.family) (not available here)"))) }
            family.show(choices, selection: font.family)
            size.value = font.size
            // Keep the kind in the label: the two rows are otherwise identical to VoiceOver.
            sizes.title.stringValue = String(localized: "\(kind.title) size: \(font.size)")
        }
        return section
    }
}

/// One theme per appearance, so a surface follows the app between light and dark as the rest of the window does.
@MainActor enum ThemeSettings {
    static func section(_ surface: String, names: @escaping (_ dark: Bool) -> [String], chosen: @escaping (_ dark: Bool) -> String, choose: @escaping (_ dark: Bool, String) -> Void) -> FormSection {
        let pickers = [true, false].map { dark in
            (dark, ChoiceButton<String>(label: dark ? String(localized: "Dark") : String(localized: "Light"), identifier: "settings-\(surface)-theme-\(dark ? "dark" : "light")", quiet: true) { choose(dark, $0) })
        }
        let section = FormSection(String(localized: "Theme"), rows: pickers.map { FormRow($0 ? String(localized: "Dark") : String(localized: "Light"), [$1]) })
        section.follow {
            for (dark, picker) in pickers { picker.show([(value: "", title: String(localized: "Default"))] + names(dark).map { (value: $0, title: $0) }, selection: chosen(dark)) }
        }
        return section
    }
}
