import AppKit

/// A field of several lines for text a program reads — a commit message, a script, a prompt with flags — rather than prose: no
/// smart quotes, dashes, text replacements or spelling corrections, which would turn `--json '.[0]'` into something a shell no
/// longer runs. It grows from `lines.lowerBound` lines to `lines.upperBound`, then scrolls. Tab leaves it.
final class PlainTextBox: PaintedView, NSTextViewDelegate {
    var changed: (String) -> Void = { _ in }
    /// Return, where it sends what is written: with Shift or Option it is a new line then.
    var submitted: (() -> Void)?
    /// Escape, where it has a use.
    var cancelled: (() -> Void)?
    var text: String {
        get { view.string }
        // Only a change from outside: rewriting what is being typed would move the caret.
        set { if view.string != newValue { view.string = newValue; showHint(); resize() } }
    }
    var isEnabled = true { didSet { view.isEditable = isEnabled; view.textColor = isEnabled ? .labelColor : .disabledControlTextColor } }
    /// As tall as the place it is given, rather than its text.
    var fills = false { didSet { tall?.isActive = !fills } }
    let view: NSTextView
    private let scroll: NSScrollView
    private let hint: NSTextField
    private let lines: ClosedRange<Int>
    private var tall: NSLayoutConstraint?

    init(placeholder: String = "", font: NSFont = .systemFont(ofSize: NSFont.systemFontSize), lines: ClosedRange<Int>, label: String, identifier: String? = nil) {
        self.lines = lines
        scroll = NSTextView.scrollableTextView()
        view = scroll.documentView as! NSTextView
        hint = .note(placeholder, font: font, color: .placeholderTextColor)
        super.init(Theme.palette.surfaceHover.nsColor)
        border = Theme.palette.border.nsColor
        radius = 10
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        view.delegate = self
        view.drawsBackground = false
        view.isRichText = false
        view.allowsUndo = true
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.isAutomaticLinkDetectionEnabled = false
        view.isAutomaticDataDetectionEnabled = false
        view.isContinuousSpellCheckingEnabled = false
        view.textContainerInset = NSSize(width: 5, height: 10)
        view.font = font
        view.textColor = .labelColor
        view.setAccessibilityLabel(label)
        if let identifier { view.setAccessibilityIdentifier(identifier) }
        hint.setAccessibilityElement(false)
        scroll.fill(self)
        addSubview(hint)
        translatesAutoresizingMaskIntoConstraints = false
        tall = heightAnchor.constraint(equalToConstant: height(CGFloat(lines.lowerBound) * line))
        tall?.isActive = true
    }

    private var line: CGFloat { view.font.map { NSLayoutManager().defaultLineHeight(for: $0) } ?? 16 }
    private func height(_ text: CGFloat) -> CGFloat { ceil(text) + 20 }
    private func resize() {
        guard let container = view.textContainer, let manager = view.layoutManager else { return }
        manager.ensureLayout(for: container)
        let next = height(min(max(manager.usedRect(for: container).height, CGFloat(lines.lowerBound) * line), CGFloat(lines.upperBound) * line))
        if tall?.constant != next { tall?.constant = next }
    }
    private func showHint() { hint.isHidden = !view.string.isEmpty }
    func textDidChange(_ notification: Notification) { showHint(); resize(); changed(view.string) }
    func textView(_ textView: NSTextView, doCommandBy command: Selector) -> Bool {
        switch command {
        case #selector(NSResponder.insertTab(_:)): window?.selectNextKeyView(nil); return true
        case #selector(NSResponder.insertBacktab(_:)): window?.selectPreviousKeyView(nil); return true
        case #selector(NSResponder.insertNewline(_:)):
            guard let submitted, NSApp.currentEvent?.modifierFlags.isDisjoint(with: [.shift, .option]) != false else { return false }
            submitted()
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            guard let cancelled else { return false }
            cancelled()
            return true
        default: return false
        }
    }
    override func layout() {
        super.layout()
        hint.preferredMaxLayoutWidth = bounds.width - 20
        hint.frame = NSRect(x: 8, y: 10, width: bounds.width - 16, height: ceil(hint.fittingSize.height))
        resize()
    }
    /// The words over it are the field's: a click on them is one in it.
    override func hitTest(_ point: NSPoint) -> NSView? { let hit = super.hitTest(point); return hit === hint ? view : hit }
}
