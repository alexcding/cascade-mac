import AppKit

/// Preferences shared by the OpenCode view and the settings preview.
struct TerminalStyle: Equatable, Sendable {
    var font = CodeFont(size: 13)
    /// Maps the saved thickening strength to a Rune font weight.
    var thicken = true
    var thickenStrength = defaultThickenStrength
    /// Theme names from the compiled catalogue. Empty uses Alabaster and Afterglow.
    var darkTheme = ""
    var lightTheme = ""
    /// Text bindings, one per line.
    var keybinds = defaultKeybinds

    var issues: [String] {
        [darkTheme, lightTheme].filter { !$0.isEmpty && !Self.hasTheme($0) }.map {
            String(localized: "No terminal theme named \($0).")
        } + keybinds.compactMap(Self.keybindProblem)
    }

    /// Theme names offered by the pickers, alphabetical. Computed once: the catalogue runs to
    /// several hundred entries and this is read inside a Picker's ForEach.
    static let themeNames: [String] = TerminalColors.allThemes.map(\.name).sorted()

    /// Whether the catalogue has this theme. A direct lookup, not a scan of `themeNames`.
    static func hasTheme(_ name: String) -> Bool { TerminalColors.theme(named: name) != nil }

    /// The keybinds a fresh install starts with. Shift+Enter sends ESC CR (a newline in
    /// Claude Code and other agent CLIs, not a submit); Shift+Backspace sends ^U to clear the line.
    static let defaultKeybinds: [String] = [
        #"shift+enter=text:\x1b\r"#,
        #"shift+backspace=text:\x15"#,
    ]

    /// Keybinds are stored as one setting, newline-separated. `nil` (never saved) means the
    /// defaults; an empty string means the user removed every binding.
    static func keybinds(fromSetting value: String?) -> [String] {
        guard let value else { return defaultKeybinds }
        return value.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
    static func keybindsSetting(_ keybinds: [String]) -> String { keybinds.joined(separator: "\n") }

    static func keybindProblem(_ binding: String) -> String? {
        let trimmed = binding.trimmingCharacters(in: .whitespaces)
        guard let eq = trimmed.firstIndex(of: "=") else { return String(localized: "Missing “=” between the key and its action.") }
        let trigger = trimmed[..<eq], action = trimmed[trimmed.index(after: eq)...]
        if trigger.isEmpty { return String(localized: "Missing the key to press.") }
        if trigger.contains(where: \.isWhitespace) { return String(localized: "The key must not contain spaces.") }
        let parts = trigger.split(separator: "+", omittingEmptySubsequences: false).map { $0.lowercased() }
        if parts.contains("") { return String(localized: "Empty part in the key combination.") }
        for modifier in parts.dropLast() where !keybindModifiers.contains(modifier) {
            return String(localized: "Unknown modifier “\(modifier)”; use shift, ctrl, alt, super or cmd.")
        }
        guard action.hasPrefix("text:"), let data = bytes(String(action.dropFirst(5))), !data.isEmpty else {
            return String(localized: "Use text: followed by text or valid byte escapes.")
        }
        return nil
    }
    private static let keybindModifiers: Set<String> = [
        "shift", "ctrl", "control", "alt", "opt", "option", "super", "cmd", "command",
    ]

    static let thickenStrengthRange: ClosedRange<Int> = 0...255
    static let defaultThickenStrength = 10
    /// Empty is the Mac's own monospaced font (`oc_style`).
    var renderFamily: String { font.family }
    var renderWeight: Float {
        let extra = max(0, Self.clampThickenStrength(thickenStrength) - Self.defaultThickenStrength)
        return thicken ? 400 + Float(extra) * 300 / Float(255 - Self.defaultThickenStrength) : 400
    }

    static func clampThickenStrength(_ value: Int) -> Int {
        min(thickenStrengthRange.upperBound, max(thickenStrengthRange.lowerBound, value))
    }
    static func clampThickenStrength(_ value: String?) -> Int {
        guard let value, let parsed = Int(value) else { return defaultThickenStrength }
        return clampThickenStrength(parsed)
    }
}

extension TerminalStyle {
    @MainActor func binding(for event: NSEvent) -> Data? {
        let key = [36: "enter", 76: "enter", 51: "backspace", 48: "tab", 53: "escape",
                   123: "left", 124: "right", 125: "down", 126: "up"][Int(event.keyCode)]
            ?? event.charactersIgnoringModifiers?.lowercased() ?? ""
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        for line in keybinds.reversed() {
            let parts = line.split(separator: "=", maxSplits: 1)
            guard parts.count == 2, Self.keybindProblem(line) == nil else { continue }
            let trigger = parts[0].lowercased().split(separator: "+")
            guard let last = trigger.last, String(last) == key else { continue }
            var required: NSEvent.ModifierFlags = []
            for part in trigger.dropLast() {
                switch part {
                case "ctrl", "control": required.insert(.control)
                case "shift": required.insert(.shift)
                case "alt", "option", "opt": required.insert(.option)
                case "cmd", "command", "super": required.insert(.command)
                default: break
                }
            }
            guard flags == required else { continue }
            return Self.bytes(String(parts[1].dropFirst(5)))
        }
        return nil
    }

    static func bytes(_ value: String) -> Data? {
        var result = Data()
        var input = value.utf8.makeIterator()
        while let byte = input.next() {
            if byte != 92 { result.append(byte); continue }
            switch input.next() {
            case 114: result.append(13)
            case 110: result.append(10)
            case 116: result.append(9)
            case 92: result.append(92)
            case 120:
                guard let a = input.next(), let b = input.next(),
                      let raw = UInt8(String(decoding: [a, b], as: UTF8.self), radix: 16) else { return nil }
                result.append(raw)
            default: return nil
            }
        }
        return result
    }
}
