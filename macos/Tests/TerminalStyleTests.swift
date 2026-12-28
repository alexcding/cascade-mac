import AppKit
import Foundation
import Testing

@Test func terminalStyleClampsSavedThickeningStrength() {
    #expect(TerminalStyle().renderFamily.isEmpty, "the Mac's own")
    #expect(TerminalStyle().renderWeight == 400)
    #expect(TerminalStyle(thickenStrength: 255).renderWeight == 700)
    #expect(TerminalStyle.defaultThickenStrength == 10)
    #expect(TerminalStyle(thicken: false).renderWeight == 400)
    #expect(TerminalStyle(font: CodeFont(family: "Menlo", size: 13)).renderFamily == "Menlo")
    #expect(TerminalStyle.clampThickenStrength("300") == TerminalStyle.thickenStrengthRange.upperBound)
    #expect(TerminalStyle.clampThickenStrength("-4") == TerminalStyle.thickenStrengthRange.lowerBound)
    #expect(TerminalStyle.clampThickenStrength("40") == 40)
    #expect(TerminalStyle.clampThickenStrength("not a number") == TerminalStyle.defaultThickenStrength)
    #expect(TerminalStyle.clampThickenStrength(nil) == TerminalStyle.defaultThickenStrength)
}

@Test func terminalStyleResolvesCatalogueThemesAndReportsUnknownOnes() throws {
    let named = TerminalStyle(darkTheme: "Xcode Dark", lightTheme: "Xcode Light")
    #expect(named.issues.isEmpty)
    #expect(TerminalColors.resolved("", dark: false).name == "Alabaster")
    #expect(TerminalColors.resolved("", dark: true).name == "Afterglow")
    #expect(TerminalColors.resolved("no such theme", dark: true).name == "Afterglow")
    #expect(TerminalColors.resolved(named.lightTheme, dark: false).name == "Xcode Light")
    #expect(TerminalColors.theme(named: named.darkTheme)?.rgb.count == 19)
    #expect(PtyTheme(.resolved("Xcode Dark", dark: false)).dark)
    #expect(!PtyTheme(.resolved("Xcode Light", dark: true)).dark)
    #expect(TerminalStyle(darkTheme: "No Such Theme").issues.count == 1)
    #expect(TerminalStyle.themeNames == TerminalStyle.themeNames.sorted())
}

@Test func terminalStyleRendersKeybindsAndSkipsMalformedOnes() {
    #expect(TerminalStyle.bytes(#"\x1b\r"#) == Data([27, 13]))
    #expect(TerminalStyle.bytes(#"\x15"#) == Data([21]))
    #expect(TerminalStyle.bytes(#"\xx"#) == nil)
    #expect(TerminalStyle.keybinds(fromSetting: nil) == TerminalStyle.defaultKeybinds)
    #expect(TerminalStyle.keybinds(fromSetting: "") == [])
    #expect(TerminalStyle.keybinds(fromSetting: "a=b\n\n c=d ") == ["a=b", "c=d"])
    #expect(TerminalStyle.keybindsSetting(["a=b", "c=d"]) == "a=b\nc=d")
    #expect(TerminalStyle.keybindProblem("shift+enter=text:x") == nil)
    #expect(TerminalStyle.keybindProblem("shift enter=text:x") != nil)
    #expect(TerminalStyle.keybindProblem("ctrl+a=unsupported") != nil)
    #expect(TerminalStyle.keybindProblem(#"ctrl+a=text:\xZZ"#) != nil)
    #expect(TerminalStyle.keybindProblem("shft+enter=text:x") != nil)
    #expect(TerminalStyle.keybindProblem("ctrl+shift+a=text:x") == nil)
}

@MainActor @Test func shellStoreKeybindsRefuseMalformedRowsAndRoundTripAnEmptyList() throws {
    let preferences = TestDefaults.store("shell-keybinds")

    let shell = ShellStore(preferences: preferences)
    #expect(shell.terminalKeybinds == TerminalStyle.defaultKeybinds)

    // A malformed row is refused whole: nothing stored, the reason shown, the list untouched.
    #expect(shell.setTerminalKeybinds(["a=text:b", "oops"]) == false)
    #expect(shell.settingsError?.contains("oops") == true)
    #expect(shell.terminalKeybinds == TerminalStyle.defaultKeybinds)
    #expect(preferences.string(forKey: "native.terminalKeybinds") == nil)

    // Re-submitting the stored list clears the stale refusal, even though nothing changes.
    #expect(shell.setTerminalKeybinds(TerminalStyle.defaultKeybinds))
    #expect(shell.settingsError?.contains("oops") != true)

    // Removing every binding persists as an empty string, which reads back as none, not defaults.
    #expect(shell.setTerminalKeybinds([]))
    #expect(shell.terminalKeybinds.isEmpty)
    #expect(preferences.string(forKey: "native.terminalKeybinds") == "")
    #expect(ShellStore(preferences: preferences).terminalKeybinds.isEmpty)
}
