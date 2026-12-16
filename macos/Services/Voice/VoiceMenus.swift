import AppKit

/// Chooses an item of a right-click menu the way a person is seen to: the menu opens where the row
/// is, the AI's pointer glides onto the item and clicks, and the item is picked, highlighted as a
/// click highlights it, the menu closing and its action sent by the menu itself.
///
/// An open menu runs its own loop, in which no Swift task runs (measured: a task's sleep ended only
/// once the menu closed), so all of it is driven from a timer in that loop's mode. The items' frames
/// are asked of the open menu (`accessibilityFrame`: AppKit's screen coordinates, right once it is
/// shown), and the pick is accessibility's `AXPick`: moving a pointer over an item highlights nothing,
/// since a warp posts no event.
@MainActor final class VoiceMenuPick: NSObject {
    private let menu: NSMenu
    /// The item to pick; none opens the menu for the person to choose from, as a right click does.
    private let item: NSMenuItem?
    private let cursor: FakeCursor?
    private let began = Date()
    private var glide: (start: NSPoint, target: NSPoint, began: Date)?
    private var pickAt: Date?
    /// Whether the item was picked; false when the menu closed first (the person clicked away, or
    /// pressed Escape) or never showed it.
    private(set) var picked = false

    /// How long the menu is shown before the pointer moves, so it is seen to open.
    static let shown: TimeInterval = 0.3
    /// Past this the menu is closed and nothing is chosen: an item to pick, and one left to the person.
    static let limit: TimeInterval = 4
    static let personLimit: TimeInterval = 60
    /// Phrases begun before it opened.
    private let onsets = VoiceOnsets.count

    init(menu: NSMenu, item: NSMenuItem?, cursor: FakeCursor?) {
        self.menu = menu
        self.item = item
        self.cursor = cursor
    }

    /// Opens `menu` as a right click `event` on `view` opens it, and returns once it has closed.
    func run(_ event: NSEvent, on view: NSView) {
        let timer = Timer(timeInterval: 1.0 / 60, target: self, selector: #selector(tick(_:)), userInfo: nil, repeats: true)
        RunLoop.main.add(timer, forMode: .common)
        NSMenu.popUpContextMenu(menu, with: event, for: view)
        timer.invalidate()
    }

    @objc private func tick(_ timer: Timer) {
        let now = Date()
        guard let item else {
            // Left open for the person to choose from, with the mouse or the keys. A phrase begun
            // closes it: nothing the app hears is read while a menu holds the main thread, and the
            // phrase may name the item, which is then picked from it opened again.
            if VoiceOnsets.count != onsets || now.timeIntervalSince(began) >= Self.personLimit {
                timer.invalidate()
                menu.cancelTracking()
            }
            return
        }
        guard now.timeIntervalSince(began) < Self.limit, !picked else {
            timer.invalidate()
            if !picked { menu.cancelTracking() }
            return
        }
        guard now.timeIntervalSince(began) >= Self.shown else { return }
        if glide == nil {
            guard let frame = Self.frame(of: item), frame.width > 0, frame.height > 0 else { return }
            let target = NSPoint(x: frame.minX + min(frame.width / 2, 40), y: frame.midY)
            glide = (cursor?.tip ?? target, target, now)
        }
        guard let glide else { return }
        let distance = hypot(glide.target.x - glide.start.x, glide.target.y - glide.start.y)
        let duration = max(FakeCursor.duration(distance), 0.12)
        let t = min(1, now.timeIntervalSince(glide.began) / duration)
        let eased = t < 0.5 ? 2 * t * t : 1 - pow(-2 * t + 2, 2) / 2
        cursor?.place(at: NSPoint(x: glide.start.x + (glide.target.x - glide.start.x) * eased,
                                  y: glide.start.y + (glide.target.y - glide.start.y) * eased))
        guard t >= 1 else { return }
        // A moment over it, the click shown, then the pick.
        if pickAt == nil {
            cursor?.showClick()
            pickAt = now.addingTimeInterval(0.15)
        } else if let pickAt, now >= pickAt {
            picked = true
            timer.invalidate()
            item.accessibilityPerformAction(NSAccessibility.Action(rawValue: "AXPick"))
        }
    }

    /// The protocol's `accessibilityFrame`, called as a method, as `AppControl` asks it.
    private static func frame(of item: NSMenuItem) -> NSRect? {
        let selector = NSSelectorFromString("accessibilityFrame")
        guard item.responds(to: selector) else { return nil }
        typealias Frame = @convention(c) (NSObject, Selector) -> NSRect
        return unsafeBitCast(item.method(for: selector), to: Frame.self)(item, selector)
    }
}

/// Phrases begun, counted on the microphone's own queue (`SpeechVoiceListener`): what an open menu,
/// in whose loop nothing of the main actor runs, can still read.
enum VoiceOnsets {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var begun = 0
    nonisolated static func began() { lock.lock(); begun += 1; lock.unlock() }
    nonisolated static var count: Int { lock.lock(); defer { lock.unlock() }; return begun }
}
