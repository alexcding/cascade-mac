import AppKit

/// The tabs of a pane, as Raycast Agents' side panel draws them: capsules sharing one grey track equally, the selected one raised
/// in Liquid Glass, each icon and title centred with Close at the leading edge under the pointer. A tab opens out from its leading
/// edge and folds back into it as it closes, the others moving with its edge; one dragged along the track takes each place it
/// passes. Short of room the others go to their icons (`CompactTabLayout`); it never scrolls.
///
/// `flat`, as the pane's second row has it: the same tabs in the address bar's own shape, an outlined capsule on the pane's colour with
/// no glass, the selected one on a plain plate while there are others. Where not even the icons fit, it scrolls to the rest.
final class TabTrack: NSView {
    struct Tab: Equatable {
        enum Sound { case playing, muted }
        let id: String
        let title: String
        var identifier: String?
        var icon: NSImage?
        var tint: NSColor? = Theme.palette.textTertiary.nsColor
        /// Its page sleeps, and loads again once picked.
        var asleep = false
        var sound: Sound?
        var closable = true
        /// Its title only says what to type.
        var hint = false
        /// How many buttons stand at its trailing end, and how many more come under the pointer. They are drawn over the tab by its owner.
        var buttons = 0, hoverButtons = 0
    }

    var select: (String) -> Void = { _ in }
    var close: (String) -> Void = { _ in }
    var toggleSound: (String) -> Void = { _ in }
    /// Moves a tab before another, or to the end for nil. With none, tabs are not dragged.
    var move: ((String, String?) -> Void)?
    var tabMenu: (String) -> NSMenu? = { _ in nil }

    private let track: PaintedView
    private let tall: CGFloat
    private let raised: NSView
    fileprivate let flat: Bool
    /// Whether the selected tab holds an address, which needs more room than a name.
    var addressed = false { didSet { if addressed != oldValue { settle(sliding: nil) } } }
    /// The least a tab's title is shown in, short of which the others go to their icons. Zero for a few with no icons: they share what room
    /// there is, and none is ever left out.
    var leastTitled = CompactTabMetrics.minTrackTitledTabWidth
    /// Told as the tabs are put in their places, each frame of a slide.
    var placed: () -> Void = {}
    /// Where the selected tab stands.
    private(set) var activeFrame: NSRect?
    var pointsAtActive: Bool { hovered != nil && hovered == active }
    private var slots: [TabSlot] = []
    private var active: String?
    private var scope: AnyHashable?
    private var edits = 0
    private var hovered: String?
    /// The plate of a flat row's selected tab, and of a glass track's under the pointer.
    fileprivate static let grey = Theme.palette.border.nsColor.withAlphaComponent(0.5)
    private var iconOnly = false
    private var drag: (id: String, grab: CGFloat, x: CGFloat)?
    private var picked: String?
    private var sliding: (link: CADisplayLink, start: CFTimeInterval, length: CFTimeInterval)?
    private var laidWidth: CGFloat = -1
    /// What holds the tabs. Where not even the icons fit a flat row it scrolls sideways under the capsule, with no scroll bar, so none is ever
    /// out of reach.
    private let shelf = Shelf()
    /// How far it is scrolled, where from and to while it slides, and how wide its tabs are together.
    private var offset: CGFloat = 0, glide: (from: CGFloat, to: CGFloat) = (0, 0), extent: CGFloat = 0
    /// The selected tab is to be brought into view: it was picked, or the tabs or the room changed.
    private var follows = true
    /// The selected tab is typed in: it stays in view.
    var held = false { didSet { if held, !oldValue { follows = true; settle(sliding: nil) } } }
    private final class Shelf: NSView {
        override var isFlipped: Bool { true }
    }

    init(flat: Bool = false) {
        self.flat = flat
        tall = flat ? CompactTabMetrics.pillHeight : CompactTabMetrics.trackHeight
        if flat {
            track = BarCapsule()
            let plate = PaintedView(TabTrack.grey)
            plate.radius = CompactTabMetrics.pillHeight / 2 - CompactTabMetrics.pillInset
            raised = plate
        } else {
            let glass = NSGlassEffectView()
            glass.style = .regular
            glass.cornerRadius = CompactTabMetrics.trackTabHeight / 2
            raised = glass
            track = PaintedView(Theme.palette.surfaceHover.nsColor)
            track.border = Theme.palette.border.nsColor
            track.fine = true
        }
        super.init(frame: .zero)
        wantsLayer = true
        raised.setAccessibilityElement(false)
        [track, shelf].forEach(addSubview)
        shelf.wantsLayer = true
        shelf.layer?.masksToBounds = flat
        shelf.addSubview(raised)
        raised.isHidden = true
        track.isHidden = true
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isFlipped: Bool { true }

    /// The tabs there are. `edits` counts those opened, closed and moved by hand in one `scope`: only such a change slides.
    /// Another scope's tabs, or one put in another's place, simply stand there.
    func show(_ tabs: [Tab], active: String?, scope: AnyHashable, edits: Int) {
        let edited = scope == self.scope && edits != self.edits && window != nil && slots.contains { !$0.leaving }
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if scope != self.scope { offset = 0 }
        if scope != self.scope || edits != self.edits || active != self.active { follows = true }
        self.scope = scope
        self.edits = edits
        self.active = active
        var next: [TabSlot] = []
        for tab in tabs {
            let slot = slots.first { $0.id == tab.id } ?? make(tab)
            slot.leaving = false
            slot.view.show(tab, active: tab.id == active, alone: tabs.count == 1)
            next.append(slot)
        }
        // A closed tab folds where it stood, after the tab it followed.
        for (index, slot) in slots.enumerated() where !tabs.contains(where: { $0.id == slot.id }) {
            guard edited else { slot.remove(); continue }
            slot.leaving = true
            let after = slots[..<index].last { before in next.contains { $0 === before } }
            next.insert(slot, at: after.flatMap { before in next.firstIndex { $0 === before } }.map { $0 + 1 } ?? 0)
        }
        slots = next
        if let drag, !tabs.contains(where: { $0.id == drag.id }) { self.drag = nil }
        track.isHidden = tabs.isEmpty
        settle(sliding: edited ? 0.3 : nil)
    }

    private func make(_ tab: Tab) -> TabSlot {
        let slot = TabSlot(id: tab.id), id = tab.id
        slot.view.track = self
        slot.view.flat = flat
        // Weakly: the view holds this, and would never go.
        slot.view.press = { [weak self, weak view = slot.view] in
            if NSEvent.modifierFlags.contains(.option), view?.tab?.closable == true { self?.close(id) } else { self?.select(id) }
        }
        slot.view.close = { [weak self] in self?.close(id) }
        slot.view.toggleSound = { [weak self] in self?.toggleSound(id) }
        shelf.addSubview(slot.view)
        shelf.addSubview(slot.rule)
        return slot
    }

    /// Where each tab is drawn now, for tests.
    var places: [(id: String, frame: NSRect)] { slots.filter { !$0.view.isHidden }.map { ($0.id, $0.view.frame.offsetBy(dx: -offset, dy: 0)) } }

    /// Its tabs' views, for tests.
    var cells: [NSView] { slots.map(\.view) }

    // MARK: Places

    private static let inset = CompactTabMetrics.trackInset, gap = CompactTabMetrics.tabSpacing

    /// Works out where each tab goes, and puts it there or slides it there from where it is.
    private func settle(sliding length: CFTimeInterval?) {
        let stay = slots.filter { !$0.leaving }
        let room = max(0, bounds.width - 2 * Self.inset)
        let layout = CompactTabLayout(ids: stay.map(\.id), activeID: active, available: room, minTitled: leastTitled,
                                      minActive: flat && !addressed ? leastTitled : CompactTabMetrics.minActiveTabWidth,
                                      squeezed: flat ? CompactTabMetrics.minTrackTitledTabWidth : nil)
        iconOnly = layout.iconOnly
        // What the glass track leaves out, a flat row scrolls to.
        let visible = flat ? stay.map(\.id) : layout.visible, scrolls = visible.count > layout.visible.count
        let count = CGFloat(visible.count)
        let even = count == 0 ? 0 : max(0, (room - Self.gap * (count - 1)) / count)
        // An address keeps what it needs to be typed in, and the others share what is left.
        let selected = addressed && count > 1 ? max(even, min(CompactTabMetrics.minActiveTabWidth, room)) : even
        let share = count > 1 ? max(0, (room - selected - Self.gap * (count - 1)) / (count - 1)) : even
        let icon = CompactTabMetrics.iconTabWidth
        let rest = scrolls ? min(addressed ? CompactTabMetrics.minActiveTabWidth : CompactTabMetrics.minTrackTitledTabWidth, room)
            : max(0, room - (count - 1) * (icon + Self.gap))
        let hasTitled = visible.contains { $0 == active }
        var x = Self.inset
        for slot in slots {
            let shown = !slot.leaving && visible.contains(slot.id)
            slot.view.isHidden = !shown && !slot.leaving
            let width = !shown ? 0 : !iconOnly ? (slot.id == active ? selected : share) : slot.id == active ? rest : hasTitled ? icon : min(share, icon)
            // One just made starts with no width, at the end of the tab before it.
            slot.from = slot.placed ? (slot.x, slot.width) : (0, 0)
            slot.to = (x, width)
            slot.opening = !slot.placed && length != nil
            if shown { slot.full = width }
            if shown { x += width + Self.gap }
        }
        extent = x - Self.gap + Self.inset
        glide = (offset, scrollable(follows ? revealed() : offset))
        follows = false
        if length != nil {
            var edge = Self.inset
            for slot in slots {
                if slot.opening { slot.from = (edge, 0) } else { edge = slot.from.x + slot.from.width + Self.gap }
            }
        }
        slots.forEach { $0.placed = true }
        laidWidth = bounds.width
        stopSliding()
        guard let length else { finish(); return }
        let link = displayLink(target: self, selector: #selector(step))
        sliding = (link, clock(), length)
        place(0)
        link.add(to: .main, forMode: .common)
    }

    /// The nearest the row can be scrolled to `x`.
    private func scrollable(_ x: CGFloat) -> CGFloat { flat ? max(0, min(x, extent - bounds.width)) : 0 }
    /// Where the selected tab is whole in view, a little of the next one beside it.
    private func revealed() -> CGFloat {
        guard let slot = slots.first(where: { $0.id == active && !$0.leaving }) else { return offset }
        let peek = min(Self.fade, max(0, (bounds.width - slot.to.width) / 2))
        return min(max(offset, slot.to.x + slot.to.width + peek - bounds.width), slot.to.x - peek)
    }
    private static let fade: CGFloat = 20

    override func scrollWheel(with event: NSEvent) {
        guard flat, extent > bounds.width + 0.5 else { return super.scrollWheel(with: event) }
        guard !held, drag == nil, sliding == nil else { return }
        // A wheel that only goes up and down turns it too.
        let turn = abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) ? event.scrollingDeltaX : event.scrollingDeltaY
        scroll(by: -turn * (event.hasPreciseScrollingDeltas ? 1 : 12))
    }
    func scroll(by distance: CGFloat) {
        offset = scrollable(offset + distance)
        glide = (offset, offset)
        place(1)
        findHovered()
    }

    /// The tabs fade out at an end with more beyond it.
    private func fadeEnds() {
        guard flat, let layer = shelf.layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        layer.cornerRadius = tall / 2
        let before = offset > 0.5, after = offset < extent - bounds.width - 0.5
        guard before || after, bounds.width > 0 else { layer.mask = nil; return }
        let mask = layer.mask as? CAGradientLayer ?? CAGradientLayer()
        mask.startPoint = CGPoint(x: 0, y: 0.5)
        mask.endPoint = CGPoint(x: 1, y: 0.5)
        let clear = CGColor(gray: 0, alpha: 0), full = CGColor(gray: 0, alpha: 1), part = NSNumber(value: Self.fade / bounds.width)
        mask.colors = [before ? clear : full, full, full, after ? clear : full]
        mask.locations = [0, part, NSNumber(value: 1 - part.doubleValue), 1]
        mask.frame = layer.bounds
        layer.mask = mask
    }

    /// The time a slide goes by, which a test moves on by itself.
    var clock: () -> CFTimeInterval = CACurrentMediaTime
    @objc func step() {
        guard let sliding else { return }
        let done = min(1, (clock() - sliding.start) / sliding.length)
        if done >= 1 { stopSliding(); finish() } else { place(1 - pow(1 - done, 3)) }
    }
    private func stopSliding() { sliding?.link.invalidate(); sliding = nil }

    private func finish() {
        slots.filter(\.leaving).forEach { $0.remove() }
        slots.removeAll(where: \.leaving)
        slots.forEach { $0.opening = false }
        place(1)
        findHovered()
    }

    private func place(_ fraction: CGFloat) {
        let height = tall - 2 * Self.inset, y = (bounds.height - height) / 2
        track.frame = NSRect(x: 0, y: (bounds.height - tall) / 2, width: bounds.width, height: tall)
        track.radius = tall / 2
        offset = glide.from + (glide.to - glide.from) * fraction
        shelf.frame = track.frame
        // Its tabs keep the row's own places, but for how far it is scrolled.
        shelf.setBoundsOrigin(NSPoint(x: offset, y: track.frame.minY))
        fadeEnds()
        var raisedFrame: NSRect?
        var before: TabSlot?
        for slot in slots {
            slot.x = slot.from.x + (slot.to.x - slot.from.x) * fraction
            slot.width = slot.from.width + (slot.to.width - slot.from.width) * fraction
            let x = drag.flatMap { $0.id == slot.id ? $0.x : nil } ?? slot.x
            slot.view.frame = NSRect(x: x, y: y, width: slot.width, height: height)
            // One opening or folding is uncovered, not squeezed: its title stands as it does at its whole width.
            slot.view.contentWidth = slot.opening || slot.leaving ? slot.full : slot.width
            slot.view.iconOnly = iconOnly && slot.id != active && !slot.leaving
            if slot.id == active, !slot.view.isHidden { raisedFrame = slot.view.frame }
            guard !slot.view.isHidden else { slot.rule.isHidden = true; continue }
            let lit = flat ? [active] : [active, hovered]
            slot.rule.isHidden = before == nil || drag != nil || lit.contains(slot.id) || lit.contains(before?.id)
            slot.rule.frame = NSRect(x: x - (Self.gap + 1) / 2, y: (bounds.height - 16) / 2, width: 1, height: 16)
            before = slot
        }
        // Alone in the address bar's shape, it is the whole of it.
        raised.isHidden = raisedFrame == nil || flat && slots.count == 1
        if let raisedFrame { raised.frame = raisedFrame }
        // Partly scrolled away, it has no place to put anything over.
        activeFrame = raisedFrame.map { $0.offsetBy(dx: -offset, dy: 0) }.flatMap { !flat || $0.minX >= -0.5 && $0.maxX <= bounds.width + 0.5 ? $0 : nil }
        placed()
    }

    override func layout() {
        super.layout()
        // Its own width changing stands the tabs where they belong; a slide goes on by itself.
        if laidWidth != bounds.width { follows = true; settle(sliding: nil) } else if sliding == nil { place(1) }
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil, sliding != nil { stopSliding(); finish() }
    }

    // MARK: The pointer

    fileprivate func hover(_ id: String, _ inside: Bool) {
        if inside { hovered = id } else if hovered == id { hovered = nil }
        slots.forEach { $0.view.hovering = $0.id == hovered }
        if sliding == nil { place(1) }
    }

    /// Tabs that moved are under a pointer that did not.
    private func findHovered() {
        guard let window else { return }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        let under = NSApp.isActive && window.isVisible && bounds.contains(point) ? slots.first { !$0.view.isHidden && $0.view.frame.contains(shelf.convert(point, from: self)) } : nil
        guard under?.id != hovered else { return }
        hovered = under?.id
        slots.forEach { $0.view.hovering = $0.id == hovered }
        place(1)
    }

    /// The pointer pulls `id`, which took hold `grab` points into it.
    fileprivate func pull(_ id: String, grab: CGFloat, to point: NSPoint) {
        guard let move else { return }
        let point = NSPoint(x: point.x + offset, y: point.y)
        // A dragged tab is the selected one; asked once, and held only when it is.
        guard id == active else {
            if picked != id { picked = id; select(id) }
            return
        }
        // Over its neighbours, and its glass with it.
        raised.layer?.zPosition = 1
        slots.forEach { $0.view.layer?.zPosition = $0.id == id ? 2 : 0 }
        drag = (id, grab, point.x - grab)
        let shown = slots.filter { !$0.leaving && !$0.view.isHidden }, others = shown.filter { $0.id != id }
        let to = others.filter { $0.to.x + $0.to.width / 2 < point.x }.count
        if to != shown.firstIndex(where: { $0.id == id }) { move(id, to < others.count ? others[to].id : nil) }
        if sliding == nil { place(1) }
    }
    fileprivate func letGo() {
        picked = nil
        guard let drag else { return }
        slots.first { $0.id == drag.id }?.x = drag.x
        self.drag = nil
        raised.layer?.zPosition = 0
        slots.forEach { $0.view.layer?.zPosition = 0 }
        settle(sliding: 0.2)
    }

    isolated deinit { sliding?.link.invalidate() }
}

/// One tab's place in the track, and the rule in the gap before it.
@MainActor private final class TabSlot {
    let id: String
    let view = TabCell()
    let rule = PaintedView(Theme.palette.border.nsColor)
    var x: CGFloat = 0, width: CGFloat = 0
    var from: (x: CGFloat, width: CGFloat) = (0, 0), to: (x: CGFloat, width: CGFloat) = (0, 0)
    /// The width it has whole.
    var full: CGFloat = 0
    var placed = false, opening = false
    var leaving = false { didSet { view.leaving = leaving } }

    init(id: String) { self.id = id; rule.setAccessibilityElement(false) }
    func remove() { view.removeFromSuperview(); rule.removeFromSuperview() }
}

private final class TabCell: NSView {
    weak var track: TabTrack?
    var press: () -> Void = {}
    var close: () -> Void = {}
    var toggleSound: () -> Void = {}
    private(set) var tab: TabTrack.Tab?
    private var active = false
    var hovering = false { didSet { if hovering != oldValue { showHover(); needsLayout = true } } }
    var iconOnly = false { didSet { if iconOnly != oldValue { showHover(); needsLayout = true } } }
    var contentWidth: CGFloat = 0 { didSet { if contentWidth != oldValue { needsLayout = true } } }
    var leaving = false
    /// Set once, as it is made.
    var flat = false { didSet { title.font = .systemFont(ofSize: flat ? 15 : 13) } }
    private var alone = false

    private let plate = PaintedView()
    private let face = TabFace()
    private let icon = NSImageView()
    private let leaf = NSImageView()
    private let title = NSTextField(labelWithString: "")
    private lazy var closer = TabCloser { [weak self] in self?.close() }
    private lazy var speaker = GlyphButton("speaker.wave.2.fill", size: 13, weight: .regular, side: 22, label: "", identifier: "mute-tab") { [weak self] in
        self?.toggleSound()
    }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true
        title.font = .systemFont(ofSize: 13)
        title.lineBreakMode = .byTruncatingTail
        leaf.image = NSImage(systemSymbolName: "leaf.fill", accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 8, weight: .bold))
        leaf.contentTintColor = Theme.palette.success.nsColor
        icon.imageScaling = .scaleProportionallyDown
        face.owner = self
        [icon, leaf, title].forEach { $0.setAccessibilityElement(false) }
        [plate, icon, leaf, title, face, speaker, closer].forEach(addSubview)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { leaving ? nil : super.hitTest(point) }
    override func mouseEntered(with event: NSEvent) { track?.hover(tab?.id ?? "", true) }
    override func mouseExited(with event: NSEvent) { track?.hover(tab?.id ?? "", false) }

    func show(_ tab: TabTrack.Tab, active: Bool, alone: Bool) {
        guard tab != self.tab || active != self.active || alone != self.alone else { return }
        self.alone = alone
        self.tab = tab
        self.active = active
        icon.image = tab.icon
        icon.contentTintColor = tab.tint
        icon.alphaValue = tab.asleep ? 0.55 : 1
        leaf.isHidden = !tab.asleep
        title.stringValue = tab.title
        title.textColor = tab.hint ? Theme.palette.textTertiary.nsColor : active ? .labelColor : Theme.palette.textSecondary.nsColor
        face.toolTip = tab.title
        if let identifier = tab.identifier { face.describe(tab.title, identifier: identifier) } else { face.describe(tab.title) }
        for element in [face, face.cell].compactMap({ $0 as? any NSAccessibilityProtocol }) {
            element.setAccessibilityRole(.radioButton)
            element.setAccessibilityValue(active ? 1 : 0)
        }
        let words = String(localized: "Close \(tab.title)")
        closer.describe(words)
        face.setAccessibilityCustomActions(tab.closable ? [NSAccessibilityCustomAction(name: words) { [weak self] in self?.close(); return true }] : nil)
        speaker.isHidden = tab.sound == nil
        if let sound = tab.sound {
            let muted = sound == .muted, words = muted ? String(localized: "Unmute this tab") : String(localized: "Mute this tab")
            speaker.image = NSImage(systemSymbolName: muted ? "speaker.slash.fill" : "speaker.wave.2.fill", accessibilityDescription: words)?
                .withSymbolConfiguration(.init(pointSize: 13, weight: .regular))
            speaker.contentTintColor = muted ? Theme.palette.textTertiary.nsColor : Theme.palette.textSecondary.nsColor
            speaker.toolTip = words
            speaker.describe(words, identifier: "mute-tab")
        }
        showHover()
        needsLayout = true
    }

    private func showHover() {
        // The selected one has its own plate; the others one under the pointer, but for a flat row's, where only the selected one has any.
        plate.color = hovering && !active && !flat ? TabTrack.grey : nil
        // One shrunk to its icon has no Close: it would cover the only place to click.
        // In the pane's second row the selected one of several always shows its own.
        closer.isHidden = !((hovering || flat && active && !alone) && tab?.closable == true && !iconOnly)
        title.isHidden = iconOnly
    }

    override func layout() {
        super.layout()
        plate.frame = bounds
        plate.radius = bounds.height / 2
        face.frame = bounds
        closer.frame = NSRect(x: 0, y: 0, width: min(bounds.width, CompactTabMetrics.trackCloseHit), height: bounds.height)
        let side: CGFloat = 16, mid = bounds.height / 2
        let iconWidth = icon.image == nil ? 0 : side
        if iconOnly {
            icon.frame = NSRect(x: (contentWidth - side) / 2, y: mid - side / 2, width: side, height: side)
            speaker.frame = .zero
        } else {
            let inset = tab?.closable == true ? CompactTabMetrics.trackTitleInset : 10, sound: CGFloat = speaker.isHidden ? 0 : 22 + 6
            let size = title.fittingSize, lead = iconWidth == 0 ? 0 : iconWidth + 6
            // Centred, but clear of what is at its end.
            let end = max(inset, CompactTabMetrics.buttons((tab?.buttons ?? 0) + (hovering ? tab?.hoverButtons ?? 0 : 0)))
            let words = max(0, min(ceil(size.width), contentWidth - inset - end - lead - sound))
            var x = max(inset, min((contentWidth - lead - words - sound) / 2, contentWidth - end - lead - words - sound))
            icon.frame = NSRect(x: x, y: mid - side / 2, width: iconWidth, height: side)
            x += lead
            title.frame = NSRect(x: x, y: mid - ceil(size.height) / 2, width: words, height: ceil(size.height))
            speaker.frame = NSRect(x: x + words + 6, y: mid - 11, width: 22, height: 22)
        }
        leaf.frame = NSRect(x: icon.frame.maxX - 7, y: icon.frame.maxY - 8, width: 10, height: 10)
    }

    /// The whole tab to press or to drag, under its Close and its speaker.
    final class TabFace: NSButton {
        weak var owner: TabCell?
        private var down: NSPoint?
        private var pulling = false

        init() {
            super.init(frame: .zero)
            title = ""
            isBordered = false
            imagePosition = .noImage
            refusesFirstResponder = true
            target = self
            action = #selector(pressed)
        }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        @objc private func pressed() { owner?.press() }
        override func menu(for event: NSEvent) -> NSMenu? { owner?.tab.flatMap { owner?.track?.tabMenu($0.id) } }
        override func mouseDown(with event: NSEvent) { down = event.locationInWindow; pulling = false }
        override func mouseDragged(with event: NSEvent) {
            guard let down, let owner, let track = owner.track, let id = owner.tab?.id else { return }
            guard pulling || abs(event.locationInWindow.x - down.x) >= 8 else { return }
            if !pulling { pulling = true; grab = track.convert(down, from: nil).x - owner.frame.minX }
            track.pull(id, grab: grab, to: track.convert(event.locationInWindow, from: nil))
        }
        private var grab: CGFloat = 0
        override func mouseUp(with event: NSEvent) {
            defer { down = nil; pulling = false }
            if pulling { owner?.track?.letGo() } else if down != nil, bounds.contains(convert(event.locationInWindow, from: nil)) { owner?.press() }
        }
    }
}

/// Close, a 20-point circle drawn in the leading end and pressed anywhere in it.
private final class TabCloser: NSButton {
    private let press: () -> Void
    private let disc = PaintedView()
    private let cross = NSImageView()

    init(press: @escaping () -> Void) {
        self.press = press
        super.init(frame: .zero)
        title = ""
        isBordered = false
        imagePosition = .noImage
        refusesFirstResponder = true
        toolTip = String(localized: "Close Tab")
        cross.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
        cross.contentTintColor = Theme.palette.textSecondary.nsColor
        cross.setAccessibilityElement(false)
        disc.radius = CompactTabMetrics.trackCloseSize / 2
        [disc, cross].forEach(addSubview)
        target = self
        action = #selector(pressed)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    @objc private func pressed() { press() }
    override func mouseEntered(with event: NSEvent) { light(true) }
    override func mouseExited(with event: NSEvent) { light(false) }
    override var isHidden: Bool { didSet { if isHidden { light(false) } } }
    private func light(_ on: Bool) {
        disc.color = on ? Theme.palette.border.nsColor : nil
        cross.contentTintColor = on ? .labelColor : Theme.palette.textSecondary.nsColor
    }
    override func layout() {
        super.layout()
        let side = CompactTabMetrics.trackCloseSize
        disc.frame = NSRect(x: (bounds.height - side) / 2, y: (bounds.height - side) / 2, width: side, height: side)
        cross.frame = disc.frame
    }
}
