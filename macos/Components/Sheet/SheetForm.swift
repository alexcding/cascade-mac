import AppKit

// A dialog's form pieces: a label above its control, a muted hint under it, a hairline-topped
// section with a title, and the dialog's own title. All in one size, the system alerts'.
extension NSFont {
    static var dialogText: NSFont { NSFont.systemFont(ofSize: NSFont.systemFontSize) }
    static var dialogTitle: NSFont { NSFont.boldSystemFont(ofSize: NSFont.systemFontSize) }
    static var dialogLabel: NSFont { NSFont.systemFont(ofSize: NSFont.systemFontSize, weight: .semibold) }
    static var dialogCode: NSFont { NSFont.monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular) }
}

extension FormStack {
    func title(_ text: String) { add(NSTextField.note(text, font: .dialogTitle), after: 16) }
    /// A control under its label.
    func label(_ text: String) { add(NSTextField.note(text, font: .dialogLabel, color: .secondaryLabelColor), after: 5) }
    /// A rule across, then the section's title.
    func section(_ title: String) {
        add(NSView.rule(), after: 16)
        add(NSTextField.note(title, font: .dialogLabel), after: 12)
    }
}

/// A muted line under a control; `code` in it is set apart. In red it is what went wrong.
final class SheetHint: NSTextField {
    static func make(_ text: String = "", code: [String] = [], bad: Bool = false) -> SheetHint {
        let hint = SheetHint(wrappingLabelWithString: "")
        hint.isSelectable = bad
        hint.show(text, code: code, bad: bad)
        return hint
    }
    func show(_ text: String, code: [String] = [], bad: Bool = false) {
        let line = NSMutableParagraphStyle()
        line.lineSpacing = 3
        let words = NSMutableAttributedString(attributedString: .marked(text, font: .dialogText, color: bad ? .systemRed : .tertiaryLabelColor, parts: code, [.font: NSFont.dialogCode]))
        words.addAttribute(.paragraphStyle, value: line, range: NSRange(location: 0, length: words.length))
        attributedStringValue = words
    }
}
