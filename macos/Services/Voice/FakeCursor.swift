import AppKit
import QuartzCore

/// The AI's pointer: it glides to what voice control or `cascade-control` is about to act on, says
/// what it is about to do, and shows the click, so a person sees what was meant before it happens.
/// By default it is the real pointer: the system's own arrow is moved there (`movesRealPointer`), with
/// the caption and the click drawn under it, and stays where it ended, yours again, once the caption
/// fades. Switched off in Settings, it is an arrow of its own drawn over the app (Skydive's agent
/// cursor, kept apart from yours), and the real pointer is never moved. Either way nothing is
/// clicked by the pointer: the action itself goes through the app.
@MainActor final class FakeCursor {
    static let shared = FakeCursor()

    /// Whether the real pointer is moved, rather than one of the AI's own drawn. On unless switched off.
    static let realPointerKey = "voiceControlRealPointer"
    static var movesRealPointer: Bool { UserDefaults.standard.object(forKey: realPointerKey) as? Bool ?? true }
    /// While a task or a program acts on its own, with no one having asked just then: it draws its
    /// own arrow and never moves the person's pointer. Counted, as `VoiceGuard` counts them: two that
    /// overlap (a task's wake during a `cascade-control do`) each hold it, and the first to end leaves
    /// it to the other.
    var ownArrow: Bool { ownArrowHolds > 0 }
    private var ownArrowHolds = 0
    func holdOwnArrow() { ownArrowHolds += 1 }
    func releaseOwnArrow() { ownArrowHolds = max(0, ownArrowHolds - 1) }

    /// Whether a call shows text under the pointer: its captions button. On unless switched off, and
    /// kept for the next call. Outside a call, where there is no such button, the text always shows.
    static let captionsKey = "voiceControlCaptions"
    var inCall = false
    var showsText: Bool { !inCall || UserDefaults.standard.object(forKey: Self.captionsKey) as? Bool ?? true }
    /// The button was pressed: text on screen now goes, or comes back, at once.
    func captionsChanged() { plate?.isHidden = !showsText }

    private var panel: NSPanel?
    private var ring: CALayer?
    private var caption: NSTextField?
    private var plate: NSView?
    private var arrow: NSImageView?
    private var fade: Task<Void, Never>?
    /// Each move's number: a newer move (voice's or `cascade-control`'s) takes over from one still
    /// gliding, which then shows no click of its own.
    private var generation = 0
    /// The panel's width: the arrow, and the caption beside and under its tip.
    private static let width: CGFloat = 460
    /// Its height now: as tall as the caption it shows needs.
    private var height: CGFloat = 120
    /// The caption's widest line.
    private static let captionWidth: CGFloat = 380
    /// The caption's type, large enough to read at a glance.
    static let captionFont = NSFont.systemFont(ofSize: 14, weight: .semibold)

    /// A caption label as the panel's, for measuring: wrapped at words, never cut short.
    static func captionLabel() -> NSTextField {
        let caption = NSTextField(wrappingLabelWithString: "")
        caption.font = captionFont
        caption.textColor = .white
        caption.maximumNumberOfLines = 0
        caption.lineBreakMode = .byWordWrapping
        caption.preferredMaxLayoutWidth = captionWidth
        return caption
    }
    private static let measuring = captionLabel()

    /// The caption's size for `text`, as the label itself lays it out (its cell's own insets
    /// included, which a measure of the text alone misses and then cuts a word): wrapped to the
    /// widest line, every line of it.
    static func captionSize(_ text: String) -> NSSize {
        measuring.stringValue = text
        let size = measuring.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: captionWidth, height: .greatestFiniteMagnitude)) ?? .zero
        return NSSize(width: min(ceil(size.width), captionWidth), height: ceil(size.height))
    }
    /// The arrow's tip, from the panel's top left.
    private static let tip = NSPoint(x: 22, y: 22)
    /// How long a move of 600 points takes. Moves are timed as Skydive's are, by the logarithm of
    /// their length, calibrated at 600 points: a move across two displays takes hardly longer than
    /// one across a window, and a short one is still seen.
    private static let calibrated: Double = 0.12

    /// A move's time: 0.12 s at 600 points, 0.06 s at 100, 0.2 s at 3000.
    static func duration(_ distance: CGFloat) -> Double {
        guard distance > 1 else { return 0 }
        return min(0.22, max(0.05, calibrated * log2(1 + Double(distance) / 600) ))
    }

    /// Moves to the middle of `frame` (screen coordinates, AppKit's) saying what it is about to do,
    /// hovers a moment, and shows a click there; returns once the click is shown, for the action
    /// to follow.
    func click(at frame: NSRect, saying text: String, whileActive: () -> Bool = { true }) async {
        guard whileActive() else { return }
        let target = NSPoint(x: frame.midX, y: frame.midY)
        let panel = self.panel ?? make()
        fade?.cancel()
        generation += 1
        let move = generation
        defer {
            if Task.isCancelled, move == generation { panel.orderOut(nil) }
        }
        let real = Self.movesRealPointer && !ownArrow
        // The real pointer is the arrow: only the caption and the click are drawn.
        arrow?.isHidden = real
        // A task acting on its own says so.
        show(ownArrow ? String(localized: "Task: \(text)") : text)
        // From where it last was, or from the real pointer the first time and after it faded.
        let start = real || !(panel.isVisible && panel.alphaValue > 0.5) ? NSEvent.mouseLocation : tipOf(panel.frame)
        panel.setFrame(frameFor(start), display: true)
        panel.alphaValue = 1
        panel.orderFrontRegardless()
        let distance = hypot(target.x - start.x, target.y - start.y)
        // Moved a frame at a time, eased in and out: a window's own frame animation is not
        // reliably drawn for a borderless panel, and the pointer then jumps rather than glides.
        let duration = Self.duration(distance)
        let began = Date()
        while move == generation, !Task.isCancelled {
            guard whileActive() else { panel.orderOut(nil); return }
            let t = min(1, Date().timeIntervalSince(began) / duration)
            let eased = t < 0.5 ? 2 * t * t : 1 - pow(-2 * t + 2, 2) / 2
            let point = NSPoint(x: start.x + (target.x - start.x) * eased, y: start.y + (target.y - start.y) * eased)
            if real { Self.warp(to: point) }
            panel.setFrame(frameFor(point), display: true)
            if t >= 1 { break }
            try? await Task.sleep(for: .milliseconds(6))
        }
        guard move == generation, !Task.isCancelled else { return }
        // A moment over it before the click, so what is about to be clicked can be seen.
        try? await Task.sleep(for: .milliseconds(50))
        guard move == generation, !Task.isCancelled else { return }
        guard whileActive() else { panel.orderOut(nil); return }
        pulse()
        try? await Task.sleep(for: .milliseconds(40))
        guard move == generation, !Task.isCancelled else { return }
        // Long enough to read what it said.
        fadeAfter(max(3, min(15, Double(text.count) / 15)))
    }

    /// Where the pointer's tip is now: the real pointer's place when it is the real one.
    var tip: NSPoint {
        guard !(Self.movesRealPointer && !ownArrow), let panel, panel.isVisible else { return NSEvent.mouseLocation }
        return tipOf(panel.frame)
    }

    /// Puts the pointer at `point` at once: one frame of a glide driven from a loop that may not
    /// await, an open menu's (`VoiceMenuPick`). Above the menu, which opened after it.
    func place(at point: NSPoint) {
        let panel = self.panel ?? make()
        fade?.cancel()
        if Self.movesRealPointer && !ownArrow { Self.warp(to: point) }
        panel.setFrame(frameFor(point), display: true)
        panel.alphaValue = 1
        panel.orderFrontRegardless()
    }

    /// The click's ring where the pointer is, then the caption fades as after a click.
    func showClick() {
        pulse()
        fadeAfter(3)
    }

    /// Says `text` under the pointer without moving or clicking: a reply, such as what to say
    /// instead of a phrase nothing could be done for. Where it last was while it still shows, else
    /// where the real pointer is; it stays long enough to be read.
    func say(_ text: String) async {
        guard showsText else { return }
        let panel = self.panel ?? make()
        fade?.cancel()
        let real = Self.movesRealPointer && !ownArrow
        arrow?.isHidden = real
        let showing = panel.isVisible && panel.alphaValue > 0.5
        show(text)
        if real || !showing { panel.setFrame(frameFor(NSEvent.mouseLocation), display: true) }
        panel.alphaValue = 1
        panel.orderFrontRegardless()
        fadeAfter(min(15, 4 + Double(text.count) / 20))
    }

    private func fadeAfter(_ seconds: Double) {
        fade = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let panel = self?.panel else { return }
            await NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.4
                panel.animator().alphaValue = 0
            }
            if !Task.isCancelled { panel.orderOut(nil) }
        }
    }

    /// Moves the real pointer to `point` (AppKit's screen coordinates, from the bottom of the main
    /// display up; Quartz counts from its top down). A warp posts no event, so it is never taken for
    /// your own move (`UserInputWatch`), and it needs no permission.
    private static func warp(to point: NSPoint) {
        guard let main = NSScreen.screens.first else { return }
        CGWarpMouseCursorPosition(CGPoint(x: point.x, y: main.frame.maxY - point.y))
        // The hardware pointer follows on from here, not from where it was before the warp.
        CGAssociateMouseAndMouseCursorPosition(1)
    }

    private func frameFor(_ tip: NSPoint) -> NSRect {
        NSRect(x: tip.x - Self.tip.x, y: tip.y - height + Self.tip.y, width: Self.width, height: height)
    }

    private func tipOf(_ frame: NSRect) -> NSPoint { NSPoint(x: frame.minX + Self.tip.x, y: frame.maxY - Self.tip.y) }

    private func show(_ text: String) {
        guard let caption, let plate, let panel else { return }
        plate.isHidden = !showsText
        caption.stringValue = text
        // Wrapped to the widest line, all of it; the plate hangs under the arrow's tip, and the
        // panel grows to hold it, its tip where it was.
        let fit = Self.captionSize(text)
        let tip = tipOf(panel.frame)
        height = Self.tip.y + 22 + fit.height + 10 + 8
        panel.setFrame(frameFor(tip), display: false)
        layOut()
        let top = height - Self.tip.y - 22
        plate.frame = NSRect(x: Self.tip.x + 22, y: top - fit.height - 10, width: fit.width + 24, height: fit.height + 10)
        caption.frame = NSRect(x: 12, y: 5, width: fit.width, height: fit.height)
    }

    /// The arrow and the click's ring at the tip, from the panel's top, whatever its height.
    private func layOut() {
        let tipY = height - Self.tip.y
        panel?.contentView?.frame = NSRect(x: 0, y: 0, width: Self.width, height: height)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ring?.frame = NSRect(x: Self.tip.x - 16, y: tipY - 16, width: 32, height: 32)
        CATransaction.commit()
        if let arrow {
            let system = NSCursor.arrow
            let scale = arrow.frame.width / max(system.image.size.width, 1)
            arrow.setFrameOrigin(NSPoint(x: Self.tip.x - system.hotSpot.x * scale, y: tipY - arrow.frame.height + system.hotSpot.y * scale))
        }
    }

    private func pulse() {
        guard let ring else { return }
        let grow = CABasicAnimation(keyPath: "transform.scale")
        grow.fromValue = 0.3
        grow.toValue = 1.5
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        let group = CAAnimationGroup()
        group.animations = [grow, fade]
        group.duration = 0.4
        ring.add(group, forKey: "click")
    }

    private func make() -> NSPanel {
        let size = NSSize(width: Self.width, height: height)
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        let content = NSView(frame: NSRect(origin: .zero, size: size))
        content.wantsLayer = true
        let tipY = height - Self.tip.y
        // The click's ring, round the tip.
        let ring = CALayer()
        ring.frame = NSRect(x: Self.tip.x - 16, y: tipY - 16, width: 32, height: 32)
        ring.cornerRadius = 16
        ring.borderWidth = 3
        ring.borderColor = NSColor.black.cgColor
        ring.backgroundColor = NSColor.black.withAlphaComponent(0.15).cgColor
        ring.opacity = 0
        content.layer?.addSublayer(ring)
        // The system's own arrow, black with a white outline, half again as large as the real one so
        // it is not taken for it; placed so its hot spot is the tip.
        let system = NSCursor.arrow
        let scale: CGFloat = 1.5
        let arrowSize = NSSize(width: system.image.size.width * scale, height: system.image.size.height * scale)
        let arrow = NSImageView(frame: NSRect(x: Self.tip.x - system.hotSpot.x * scale,
                                              y: tipY - arrowSize.height + system.hotSpot.y * scale,
                                              width: arrowSize.width, height: arrowSize.height))
        arrow.image = system.image
        arrow.imageScaling = .scaleProportionallyUpOrDown
        arrow.shadow = {
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
            shadow.shadowBlurRadius = 3
            shadow.shadowOffset = NSSize(width: 0, height: -1)
            return shadow
        }()
        content.addSubview(arrow)
        self.arrow = arrow
        // What it is about to do, on a black plate outlined in white, as the arrow is.
        let plate = NSView()
        plate.wantsLayer = true
        plate.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.85).cgColor
        plate.layer?.borderColor = NSColor.white.cgColor
        plate.layer?.borderWidth = 1.5
        plate.layer?.cornerRadius = 12
        // Never cut short: as many lines as it takes.
        let caption = Self.captionLabel()
        plate.addSubview(caption)
        content.addSubview(plate)
        panel.contentView = content
        self.panel = panel
        self.ring = ring
        self.caption = caption
        self.plate = plate
        return panel
    }
}
