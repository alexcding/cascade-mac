import AppKit

/// The line drafted for a terminal together with a paired phone, or what the phone is dictating.
/// Only the unsent line is synchronized. Shell output continues to use the PTY.
final class TerminalInputField: NSView, NSTextFieldDelegate {
    private let session: TerminalSession
    private var input: SessionInput { session.lineInput }
    private let glass = NSGlassEffectView()
    private let content = PaintedView()
    private let field = NSTextField()
    private let phone = NSImageView(image: NSImage(systemSymbolName: "iphone", accessibilityDescription: nil)!)
    private let error = NSTextField(wrappingLabelWithString: "")
    private let send: GlyphButton

    init(session: TerminalSession) {
        self.session = session
        send = GlyphButton("arrow.up.circle.fill", size: 15, weight: .regular, side: 22, label: String(localized: "Send")) { [weak session] in
            if let session { session.lineInput.sendLine(to: session) }
        }
        super.init(frame: .zero)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.lineBreakMode = .byWordWrapping
        field.cell?.isScrollable = false
        field.cell?.wraps = true
        field.maximumNumberOfLines = 5
        field.delegate = self
        error.font = .preferredFont(forTextStyle: .caption1)
        error.textColor = Theme.palette.danger.nsColor
        [field, phone, send, error].forEach(content.addSubview)
        glass.cornerRadius = 16
        glass.contentView = content
        glass.fill(self)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    static func shown(_ input: SessionInput) -> Bool { input.connected || !input.text.isEmpty || input.recording != nil }

    /// Shows what the models say now, and how high it is at this width.
    func height(for width: CGFloat) -> CGFloat {
        let recording = input.recording, text = recording?.text ?? input.text
        // Not under a person composing a character.
        if field.stringValue != text, (field.currentEditor() as? NSTextView)?.hasMarkedText() != true { field.stringValue = text }
        field.placeholderString = recording == nil ? String(localized: "Shared terminal draft") : String(localized: "Dictating on mobile…")
        field.setAccessibilityLabel(recording == nil ? field.placeholderString : String(localized: "Mobile dictation"))
        field.isEnabled = recording?.ready ?? true
        phone.isHidden = recording == nil
        send.isHidden = recording != nil
        send.isEnabled = !input.sendingLine && !input.text.isEmpty
        error.stringValue = input.lineError ?? ""
        error.isHidden = input.lineError == nil
        return 24 + rows(width).field + (error.isHidden ? 0 : 6 + rows(width).error)
    }

    private func rows(_ width: CGFloat) -> (field: CGFloat, error: CGFloat) {
        func height(_ field: NSTextField, _ width: CGFloat) -> CGFloat {
            ceil(field.cell!.cellSize(forBounds: NSRect(x: 0, y: 0, width: max(40, width), height: .greatestFiniteMagnitude)).height)
        }
        let line = ceil(field.font!.boundingRectForFont.height)
        return (max(22, min(height(field, width - 54), line * 5)), height(error, width - 24))
    }

    override func layout() {
        super.layout()
        content.frame = bounds
        let rows = rows(bounds.width), dictating = !phone.isHidden
        field.frame = NSRect(x: dictating ? 42 : 12, y: 12, width: max(0, bounds.width - 54), height: rows.field)
        phone.frame = NSRect(x: 12, y: 12, width: 22, height: 22)
        send.frame = NSRect(x: bounds.width - 34, y: 12, width: 22, height: 22)
        error.frame = NSRect(x: 12, y: 18 + rows.field, width: max(0, bounds.width - 24), height: rows.error)
    }

    func controlTextDidChange(_ notification: Notification) {
        if let recording = input.recording { recording.text = field.stringValue } else { input.text = field.stringValue }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
        guard command == #selector(NSResponder.insertNewline(_:)), input.recording == nil else { return false }
        input.sendLine(to: session)
        return true
    }
}
