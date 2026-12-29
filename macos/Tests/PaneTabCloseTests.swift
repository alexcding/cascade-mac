import AppKit
import Foundation
import Testing

/// The pane's track in a real window, read back as it moves: a closed tab folds back into its leading edge and an opened one opens
/// out from it, the others moving with its edge.
@MainActor private final class Strip {
    let track = TabTrack(), window: NSWindow
    var ids: [String], active: String?, edits = 0, scope = "one"

    init(_ ids: [String], active: String?, width: CGFloat = 1000) {
        _ = NSApplication.shared
        self.ids = ids; self.active = active
        window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: width, height: 52), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        track.fill(window.contentView!)
        window.showAside()
        show()
        window.contentView!.layoutSubtreeIfNeeded()
    }
    func show() { track.show(ids.map { TabTrack.Tab(id: $0, title: "Tab \($0)", icon: NSImage(systemSymbolName: "globe", accessibilityDescription: nil)) }, active: active, scope: scope, edits: edits) }
    func close(_ id: String) { ids.removeAll { $0 == id }; edits += 1; if active == id { active = ids.last }; show() }
    func open(_ id: String, at index: Int) { ids.insert(id, at: index); edits += 1; active = id; show() }

    /// Every place the tabs stood at until they came to rest, a frame at a time by a clock of the test's own.
    func watch(_ change: (Strip) -> Void) -> [[(id: String, frame: NSRect)]] {
        var now: CFTimeInterval = 0
        track.clock = { now }
        var seen = [track.places]
        change(self)
        seen.append(track.places)
        while now < 0.4 { now += 1.0 / 60; track.step(); seen.append(track.places) }
        return seen
    }
    func button(_ words: String) -> NSButton? {
        func find(_ view: NSView) -> NSButton? {
            if let button = view as? NSButton, button.accessibilityLabel() == words || button.cell?.accessibilityLabel() == words { return button }
            return view.subviews.lazy.compactMap(find).first
        }
        return find(track)
    }
}

/// The tabs share the track's inside equally, 2 apart.
private func expectEqualShares(_ places: [(id: String, frame: NSRect)]) {
    let inside = 1000 - 2 * CompactTabMetrics.trackInset
    let share = (inside - CGFloat(places.count - 1) * CompactTabMetrics.tabSpacing) / CGFloat(places.count)
    for (index, place) in places.enumerated() {
        #expect(abs(place.frame.width - share) < 0.5 && abs(place.frame.minX - CompactTabMetrics.trackInset - CGFloat(index) * (share + CompactTabMetrics.tabSpacing)) < 0.5, "\(place)")
    }
}

/// What holds while a tab comes or goes: it only grows or only narrows, is seen part way, and no two tabs overlap.
private func expectSlides(_ seen: [[(id: String, frame: NSRect)]], tab: String, opening: Bool) {
    let widths = seen.map { places in places.first { $0.id == tab }?.frame.width ?? 0 }
    #expect(zip(widths, widths.dropFirst()).allSatisfy { opening ? $1 >= $0 - 0.5 : $1 <= $0 + 0.5 }, "\(widths)")
    let whole = widths.max() ?? 0
    #expect(widths.contains { $0 > 4 && $0 < whole - 4 }, "never seen part way: \(widths)")
    for places in seen {
        #expect(zip(places, places.dropFirst()).allSatisfy { $1.frame.minX >= $0.frame.maxX - 0.5 }, "\(places)")
    }
}

@MainActor @Test(.timeLimit(.minutes(1)), .serialized, arguments: [
    ("A", "C"), ("E", "C"), ("C", "C"), ("B", "C"), ("A", "A"), ("E", "E"), ("D", "B"),
]) func aClosedPaneTabFoldsAndTheOthersShareItsRoom(closing: String, active: String) {
    let strip = Strip(["A", "B", "C", "D", "E"], active: active)
    defer { strip.window.close() }
    expectEqualShares(strip.track.places)
    let seen = strip.watch { $0.close(closing) }
    #expect(seen.last?.map(\.id) == ["A", "B", "C", "D", "E"].filter { $0 != closing })
    expectSlides(seen, tab: closing, opening: false)
    expectEqualShares(strip.track.places)
}

@MainActor @Test(.timeLimit(.minutes(1)), .serialized, arguments: [0, 2, 5])
func anOpenedPaneTabOpensOutAndTheOthersMakeRoom(at index: Int) {
    let strip = Strip(["A", "B", "C", "D", "E"], active: "C")
    defer { strip.window.close() }
    let seen = strip.watch { $0.open("F", at: index) }
    var ids = ["A", "B", "C", "D", "E"]
    ids.insert("F", at: index)
    #expect(seen.last?.map(\.id) == ids)
    expectSlides(seen, tab: "F", opening: true)
    expectEqualShares(strip.track.places)
}

/// A New Tab swapped for what was picked in it, and another session's tabs, simply stand there.
@MainActor @Test func aSwappedPaneTabAndAnotherSessionsTabsDoNotSlide() {
    let strip = Strip(["A", "B"], active: "B")
    defer { strip.window.close() }
    strip.ids = ["A", "C"]; strip.active = "C"; strip.show()
    #expect(strip.track.places.map(\.id) == ["A", "C"])
    expectEqualShares(strip.track.places)
    strip.ids = ["X", "Y", "Z"]; strip.active = "X"; strip.scope = "two"; strip.edits = 9; strip.show()
    #expect(strip.track.places.map(\.id) == ["X", "Y", "Z"])
    expectEqualShares(strip.track.places)
}

/// Past 120 points a tab, the track's others go to their icons, all in view; it never scrolls.
@MainActor @Test func aFullTrackShowsTheOthersAsIconsAndNeverScrolls() {
    let names = ["A", "B", "C", "D", "E", "F", "G", "H", "I"]
    let strip = Strip(names, active: "I")
    defer { strip.window.close() }
    let places = strip.track.places
    #expect(places.map(\.id) == names)
    #expect(places.dropLast().allSatisfy { $0.frame.width == CompactTabMetrics.iconTabWidth })
    #expect((places.last?.frame.width ?? 0) >= CompactTabMetrics.minTrackTitledTabWidth)
    #expect(abs((places.last?.frame.maxX ?? 0) - (1000 - CompactTabMetrics.trackInset)) < 0.5)
}

/// The pane's second row: the tabs share the address bar's capsule, and short of room an address keeps enough to be typed in.
@MainActor @Test func aFlatRowsTabsShareTheCapsuleAndAnAddressKeepsItsRoom() {
    let track = TabTrack(flat: true)
    func widths(_ count: Int, in width: CGFloat) -> [CGFloat] {
        track.frame = NSRect(x: 0, y: 0, width: width, height: TabRow.height)
        track.show((0..<count).map { TabTrack.Tab(id: "\($0)", title: "Tab \($0)") }, active: "0", scope: "one", edits: 0)
        track.layoutSubtreeIfNeeded()
        #expect(track.activeFrame == track.places.first?.frame && abs((track.places.last?.frame.maxX ?? 0) - (width - CompactTabMetrics.pillInset)) < 0.5)
        return track.places.map(\.frame.width)
    }
    #expect(widths(1, in: 300) == [296] && widths(2, in: 300) == [147, 147])
    #expect(widths(4, in: 300).dropFirst().allSatisfy { $0 == CompactTabMetrics.iconTabWidth })
    track.addressed = true
    #expect(widths(4, in: 246) == [128, 36, 36, 36], "none is left out while there is room to press it")
    #expect(widths(2, in: 310) == [180, 124] && widths(2, in: 800) == [397, 397])
}

/// More tabs than there is room for even as icons: the row scrolls to every one, and to the one selected.
@MainActor @Test func aFlatRowScrollsToTheTabsThatDoNotFit() throws {
    let track = TabTrack(flat: true), names = (0..<12).map(String.init), width: CGFloat = 300
    track.frame = NSRect(x: 0, y: 0, width: width, height: TabRow.height)
    func show(_ active: String) {
        track.show(names.map { TabTrack.Tab(id: $0, title: "Tab \($0)") }, active: active, scope: "one", edits: 0)
        track.layoutSubtreeIfNeeded()
    }
    func place(_ id: String) -> NSRect { track.places.first { $0.id == id }?.frame ?? .zero }
    func inView(_ frame: NSRect) -> Bool { frame.width > 0 && frame.minX >= 0 && frame.maxX <= width }
    show("11")
    #expect(track.places.map(\.id) == names && inView(place("11")) && !inView(place("0")))
    #expect(abs(place("11").maxX - (width - CompactTabMetrics.trackInset)) < 0.5, "at its end there is nothing beyond")
    track.scroll(by: -5000)
    #expect(place("0").minX == CompactTabMetrics.trackInset && track.activeFrame == nil, "nothing is put over a tab scrolled away")
    // Shown again with nothing changed, it stays where the person scrolled to; another picked is brought into view.
    show("11")
    #expect(inView(place("0")))
    show("6")
    #expect(inView(place("6")) && track.activeFrame == place("6"))
    track.scroll(by: 5000)
    track.held = true
    #expect(inView(place("6")), "typed in, it is in view")
}

/// A press selects or closes; a tab dragged past the next one's middle takes its place and lands there.
@MainActor @Test func paneTabsArePressedClosedAndDragged() throws {
    let strip = Strip(["A", "B", "C"], active: "A")
    defer { strip.window.close() }
    var selected: [String] = [], closed: [String] = [], moves: [String] = []
    strip.track.select = { selected.append($0) }
    strip.track.close = { closed.append($0) }
    strip.track.move = { id, before in
        moves.append("\(id)<\(before ?? "end")")
        strip.ids.removeAll { $0 == id }
        strip.ids.insert(id, at: before.flatMap { strip.ids.firstIndex(of: $0) } ?? strip.ids.count)
        strip.edits += 1
        strip.show()
    }
    try #require(strip.button("Tab B")).performClick(nil)
    #expect(selected == ["B"])
    let close = try #require(strip.button(String(localized: "Close \("Tab B")")))
    #expect(close.isHidden, "Close is there only under the pointer")
    close.isHidden = false
    close.performClick(nil)
    #expect(closed == ["B"])

    let face = try #require(strip.button("Tab A"))
    func event(_ type: NSEvent.EventType, _ x: CGFloat) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: 26), modifierFlags: [], timestamp: 0, windowNumber: strip.window.windowNumber,
                                        context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    }
    face.mouseDown(with: try event(.leftMouseDown, 100))
    face.mouseDragged(with: try event(.leftMouseDragged, 104))
    #expect(moves.isEmpty, "a few points are still a press")
    face.mouseDragged(with: try event(.leftMouseDragged, 400))
    #expect(moves.isEmpty && strip.track.places.first?.frame.minX ?? 0 > 200, "it follows the pointer")
    face.mouseDragged(with: try event(.leftMouseDragged, 560))
    #expect(moves == ["A<C"])
    let up = try event(.leftMouseUp, 560)
    _ = strip.watch { _ in face.mouseUp(with: up) }
    #expect(strip.track.places.map(\.id) == ["B", "A", "C"] && selected == ["B"])
    expectEqualShares(strip.track.places)
}

/// A tab gone from the strip is let go, its views with it.
@MainActor @Test func aTabGoneFromTheStripIsLetGo() async throws {
    let strip = Strip(["A", "B", "C"], active: "A")
    defer { strip.window.close() }
    final class Held { weak var view: NSView?; init(_ view: NSView) { self.view = view } }
    let held = autoreleasepool { strip.track.cells.map(Held.init) }
    try #require(held.count == 3)
    autoreleasepool { strip.ids = ["A"]; strip.show() }
    try await settle { held.dropFirst().allSatisfy { $0.view == nil } }
    #expect(held[0].view != nil && held[1].view == nil && held[2].view == nil)
}

private typealias StripCapture = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?

/// Drawn in a real window, in light and dark, and written out to look at.
@MainActor @Test func trackStripIsDrawnAcrossItsRow() async throws {
    let capture = unsafeBitCast(try #require(dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage")), to: StripCapture.self)
    for dark in [false, true] {
        let strip = Strip(["A", "B", "C"], active: "B", width: 560)
        defer { strip.window.close() }
        strip.window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        var drawn: NSBitmapImageRep?, differs = false
        for _ in 0..<50 where !differs {
            try await Task.sleep(for: .milliseconds(100))
            let image = try #require(capture(.null, CGWindowListOption.optionIncludingWindow.rawValue, UInt32(strip.window.windowNumber), 1)?.takeRetainedValue())
            let bitmap = NSBitmapImageRep(cgImage: image)
            drawn = bitmap
            let scale = CGFloat(bitmap.pixelsWide) / 560
            func bright(_ x: CGFloat, _ y: CGFloat) -> CGFloat { bitmap.colorAt(x: Int(x * scale), y: Int(y * scale))?.usingColorSpace(.sRGB)?.brightnessComponent ?? 0 }
            differs = [30, 530].allSatisfy { abs(bright($0, 26) - bright(280, 3)) > 0.005 }
        }
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("cascade-track-strip-\(dark ? "dark" : "light").png")
        try #require(drawn?.representation(using: .png, properties: [:])).write(to: path)
        print("Track strip: \(path.path)")
        #expect(differs, "dark=\(dark): the track spans its row")
    }
}
