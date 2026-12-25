import AppKit

/// The sidebar keeps its tint when the window loses focus.
final class SidebarBackdropView: NSVisualEffectView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        material = .titlebar
        blendingMode = .behindWindow
        state = .active
        let wash = BackdropWash(frame: bounds)
        wash.autoresizingMask = [.width, .height]
        addSubview(wash)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// The backdrop's wash: colour only, so neither VoiceOver nor the pointer finds it. A layer takes a
/// resolved colour, so it is resolved again when the appearance changes.
private final class BackdropWash: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        setAccessibilityElement(false)
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func paint() {
        effectiveAppearance.performAsCurrentDrawingAppearance { layer?.backgroundColor = Theme.sidebarWash.cgColor }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        paint()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        paint()
    }
}
