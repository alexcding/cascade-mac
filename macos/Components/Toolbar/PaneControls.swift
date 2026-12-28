import AppKit

/// The context pane's buttons in the toolbar, in one capsule: New Tab, Maximize Panel and the pane's toggle, the first two
/// only while the pane is open. They are one toolbar item, as AppKit slides an item put in, shown or hidden over half a second,
/// whatever the animation context says, and has no way to turn that off: going to a session whose pane is open must not move them.
final class PaneControls: NSStackView {
    struct Button {
        let id: String, label: String, symbol: String
        /// As wide as AppKit makes its own button for the symbol (measured).
        let width: CGFloat
        var help: String?
        var enabled = true
        let press: @MainActor () -> Void
    }
    static let newTabWidth: CGFloat = 42, maximizeWidth: CGFloat = 48, toggleWidth: CGFloat = 56
    /// What the capsule takes of the pane's trailing end, with the toolbar's margin after it and a gap before it, for the tab strip
    /// under it to keep clear of: all three buttons, or the toggle alone.
    static let inset = newTabWidth + maximizeWidth + toggleInset, toggleInset = toggleWidth + 8 + 8

    private var made: [String: SymbolButton] = [:]

    init() {
        super.init(frame: .zero)
        spacing = 0
        detachesHiddenViews = true
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ buttons: [Button]) {
        for (id, button) in made where !buttons.contains(where: { $0.id == id }) { button.isHidden = true }
        for (index, spec) in buttons.enumerated() {
            let button = made[spec.id] ?? SymbolButton()
            if made[spec.id] == nil {
                made[spec.id] = button
                NSLayoutConstraint.activate([button.widthAnchor.constraint(equalToConstant: spec.width), button.heightAnchor.constraint(equalToConstant: 36)])
                insertArrangedSubview(button, at: min(index, arrangedSubviews.count))
            }
            button.show(spec)
        }
    }

    private final class SymbolButton: NSButton {
        /// AppKit's own toolbar symbols, measured.
        private static let look = NSImage.SymbolConfiguration(pointSize: 15.5, weight: .medium, scale: .large)
        private var symbol = "", press: @MainActor () -> Void = {}
        init() {
            super.init(frame: .zero)
            isBordered = false
            symbolConfiguration = Self.look
            imagePosition = .imageOnly
            refusesFirstResponder = true
            target = self
            action = #selector(pressed)
        }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        func show(_ spec: Button) {
            press = spec.press
            if symbol != spec.symbol {
                symbol = spec.symbol
                image = NSImage(systemSymbolName: spec.symbol, accessibilityDescription: spec.label)
            }
            let help = spec.help ?? spec.label
            if toolTip != help { toolTip = help }
            if isEnabled != spec.enabled { isEnabled = spec.enabled }
            if isHidden { isHidden = false }
            describe(spec.label, identifier: spec.id)
        }
        @objc private func pressed() { press() }
    }
}
