import AppKit
import Foundation
import Observation
import SwiftUI
import Testing

/// The pane's track, closing tabs from the leading end, the trailing end and the middle and opening
/// them in the same places, drawn in a real window and read back frame by frame: a closed tab folds
/// back into its leading edge and an opened one opens out from it, the others moving with its edge.

@MainActor @Observable private final class StripTabs {
    var ids: [String]
    var active: String?
    /// Tabs opened and closed, as `WorkspaceContext.tabEdits`: what the row animates on.
    var edits = 0
    init(_ ids: [String], active: String?) { self.ids = ids; self.active = active }

    /// As the pane closes a tab: the selected one hands the selection to the last tab.
    func close(_ id: String) {
        guard let index = ids.firstIndex(of: id) else { return }
        ids.remove(at: index); edits += 1
        if active == id { active = ids.last }
    }

    /// As the pane opens a tab: in its place, and selected.
    func open(_ id: String, at index: Int) {
        ids.insert(id, at: index); edits += 1
        active = id
    }
}

/// What each tab view showed, by the storage it was drawn with: a storage seen under two ids is a
/// view SwiftUI reused for another tab.
@MainActor private final class ProbeLog {
    var shown: [UUID: Set<String>] = [:]
    func saw(_ id: String, _ token: UUID) { shown[token, default: []].insert(id) }
    var reused: [Set<String>] { shown.values.filter { $0.count > 1 } }
}

private struct Probe: View {
    let id: String
    let color: NSColor
    let log: ProbeLog
    @State private var token = UUID()
    var body: some View {
        Rectangle().fill(Color(nsColor: color))
            .frame(maxWidth: .infinity).frame(height: 28)
            .onChange(of: id, initial: true) { _, id in log.saw(id, token) }
    }
}

/// Hues far enough apart to be told from each other as a display gives them back: green comes back yellower.
private let probeColors: [String: NSColor] = [
    "A": NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1), "B": NSColor(srgbRed: 0, green: 0.8, blue: 0, alpha: 1),
    "C": NSColor(srgbRed: 0, green: 0, blue: 1, alpha: 1), "D": NSColor(srgbRed: 1, green: 0.8, blue: 0, alpha: 1),
    "E": NSColor(srgbRed: 0.8, green: 0, blue: 0.8, alpha: 1), "F": NSColor(srgbRed: 0, green: 0.8, blue: 0.8, alpha: 1),
    "G": NSColor(srgbRed: 0.75, green: 1, blue: 0, alpha: 1), "H": NSColor(srgbRed: 0, green: 0.5, blue: 1, alpha: 1),
    "I": NSColor(srgbRed: 1, green: 0, blue: 0.5, alpha: 1),
]

private struct StripHost: View {
    let tabs: StripTabs
    let log: ProbeLog
    var body: some View {
        CompactTabPill(ids: tabs.ids, activeID: tabs.active, available: 1000, maxTabWidth: CompactTabMetrics.maxStripTabWidth,
                       select: { tabs.active = $0 }, move: { _, _ in }, edits: tabs.edits) { id, _ in
            // As the pane draws a tab: from the model, so a tab that has closed has nothing to draw.
            if tabs.ids.contains(id) { Probe(id: id, color: probeColors[id]!, log: log) }
        }
        .environment(\.compactTabStyle, .track)
        // As the pane's row (`BrowserCompactTabBar`): the strip's edits are animated.
        .animation(.snappy(duration: 0.3), value: tabs.edits)
        .frame(width: 1000, height: 40, alignment: .leading)
        .background(Color.white)
    }
}

private typealias StripCapture = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?

/// One run of a tab's colour across the row, in points.
private struct Run: Equatable { let name: String; let start: Int; let end: Int; var width: Int { end - start + 1 } }

/// The row as runs of tab colours, the strip's own background left out.
@MainActor private func runs(_ bitmap: NSBitmapImageRep, scale: CGFloat) -> [Run] {
    var result: [Run] = []
    var current: String?, start = 0
    let y = bitmap.pixelsHigh / 2
    for x in 0...1000 {
        var name = "_"
        if x < 1000, let pixel = bitmap.colorAt(x: Int((CGFloat(x) + 0.5) * scale), y: y)?.usingColorSpace(.sRGB),
           pixel.saturationComponent > 0.3, pixel.brightnessComponent > 0.4 {
            // By hue: the capture comes back in the display's colour space, so exact values drift.
            let best = probeColors.min { hueDistance($0.value.hueComponent, pixel.hueComponent) < hueDistance($1.value.hueComponent, pixel.hueComponent) }!
            name = hueDistance(best.value.hueComponent, pixel.hueComponent) < 0.06 ? best.key : "?"
        }
        if name != current {
            if let current, current != "_" { result.append(Run(name: current, start: start, end: x - 1)) }
            current = name; start = x
        }
    }
    // Mid-slide a tab stands on a fraction of a point, and the rule before it can cut a pixel off its
    // edge: one tab's runs that close a gap that small are one run.
    return result.reduce(into: []) { merged, run in
        if let last = merged.last, last.name == run.name, run.start - last.end <= 3 {
            merged[merged.count - 1] = Run(name: run.name, start: last.start, end: run.end)
        } else { merged.append(run) }
    }
}

private func hueDistance(_ a: CGFloat, _ b: CGFloat) -> CGFloat { min(abs(a - b), 1 - abs(a - b)) }

private func describe(_ runs: [Run]) -> String { runs.map { "\($0.name)\($0.start)-\($0.end)" }.joined(separator: " ") }

/// Makes `change` to A…E with `active` selected, drawing each tab as the pane does — from the model,
/// so a closed tab has nothing of its own to draw — and records the strip for half a second.
@MainActor private func record(active: String?, ids: [String] = ["A", "B", "C", "D", "E"], prepare: (StripTabs) -> Void = { _ in }, change: (StripTabs) -> Void) async throws -> (before: [Run], frames: [(ms: Double, runs: [Run])], after: [Run], reused: [Set<String>]) {
    _ = NSApplication.shared
    let capture = unsafeBitCast(try #require(dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage")), to: StripCapture.self)
    let tabs = StripTabs(ids, active: active)
    let log = ProbeLog()
    let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 1000, height: 40), styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.appearance = NSAppearance(named: .aqua)
    window.contentView = NSHostingView(rootView: StripHost(tabs: tabs, log: log))
    window.showAside()
    defer { window.close() }
    func frame() throws -> [Run] {
        let image = try #require(capture(.null, 1 << 3, UInt32(window.windowNumber), 1 | 8)?.takeRetainedValue())
        let bitmap = NSBitmapImageRep(cgImage: image)
        return runs(bitmap, scale: CGFloat(bitmap.pixelsWide) / 1000)
    }
    try await Task.sleep(for: .milliseconds(400))
    prepare(tabs)
    try await Task.sleep(for: .milliseconds(500))
    let before = try frame()
    change(tabs)
    var frames: [(ms: Double, runs: [Run])] = []
    let start = Date()
    while Date().timeIntervalSince(start) < 0.5 {
        try await Task.sleep(for: .milliseconds(10))
        frames.append((Date().timeIntervalSince(start) * 1000, try frame()))
    }
    try await Task.sleep(for: .milliseconds(300))
    return (before, frames, try frame(), log.reused)
}

private typealias Recording = (before: [Run], frames: [(ms: Double, runs: [Run])], after: [Run], reused: [Set<String>])

/// The first frame that changed, if it came soon enough to show the animation's start.
private func early(_ recording: Recording) -> (ms: Double, runs: [Run])? {
    recording.frames.first { $0.runs != recording.before }.flatMap { $0.ms < 200 ? $0 : nil }
}

/// Records `change`, again when the first changed frame came too late to show the animation: the
/// main actor was busy (the rest of the suite runs alongside), or it caught too few frames to see
/// the animation: such a run says nothing.
@MainActor private func recordInTime(active: String, inTime: (Recording) -> Bool = { early($0) != nil && $0.frames.count >= 15 },
                                      change: (StripTabs) -> Void) async throws -> Recording {
    var recording = try await record(active: active, change: change)
    for _ in 0..<4 where !inTime(recording) { recording = try await record(active: active, change: change) }
    return recording
}

/// Writes a run's frames to `$PANE_TABS_REPORT/<name>.txt` when that is set (pass it to the test
/// process as `TEST_RUNNER_PANE_TABS_REPORT`), to read what the strip did.
private func dump(_ recording: Recording, as name: String) {
    guard let folder = ProcessInfo.processInfo.environment["PANE_TABS_REPORT"] else { return }
    try? report(recording).write(toFile: "\(folder)/\(name).txt", atomically: true, encoding: .utf8)
}

private func report(_ recording: Recording) -> String {
    "before: \(describe(recording.before))\n" + recording.frames.map { String(format: "%3.0fms ", $0.ms) + describe($0.runs) }.joined(separator: "\n")
        + "\nafter: \(describe(recording.after))"
}

/// What holds while a tab comes or goes: no view drawn for another tab, no frame with a colour of
/// no tab, frames between how the strip was and how it ends (so it animated), and the tab that
/// changes only ever growing as it opens or narrowing as it closes, never jumping.
private func expectAnimated(_ recording: Recording, tab: String, opening: Bool, label: String) {
    #expect(recording.reused.isEmpty, "\(label): a view drawn for one tab was reused for another: \(recording.reused)")
    let between = recording.frames.filter { $0.runs != recording.before && $0.runs != recording.after }
    #expect(between.count >= 3, "\(label): too few frames in between to be an animation:\n\(report(recording))")
    var last: Int? = opening ? 0 : recording.before.first { $0.name == tab }?.width
    for (number, frame) in recording.frames.enumerated() {
        #expect(!frame.runs.contains { $0.name == "?" }, "\(label) frame \(number): \(describe(frame.runs))")
        let width = frame.runs.first { $0.name == tab }?.width ?? 0
        if let previous = last {
            #expect(opening ? width >= previous - 2 : width <= previous + 2,
                    "\(label) frame \(number): \(tab) went from \(previous) to \(width):\n\(report(recording))")
        }
        last = width
    }
    // Drawn part way, not gone at once and its slot left empty.
    let full = opening ? recording.after.first { $0.name == tab }?.width ?? 0 : recording.before.first { $0.name == tab }?.width ?? 0
    #expect(between.contains { frame in frame.runs.contains { $0.name == tab && $0.width > 8 && $0.width < full - 8 } },
            "\(label): \(tab) is never seen part way:\n\(report(recording))")
}

/// The tabs share the track's 1000 points equally, 2 apart.
private func expectEqualShares(_ runs: [Run], label: String) {
    let share = (1000 - CGFloat(runs.count - 1) * CompactTabMetrics.tabSpacing) / CGFloat(runs.count)
    for run in runs {
        #expect(abs(CGFloat(run.width) - share) <= 2, "\(label): \(run.name) is \(run.width) wide, not \(Int(share)): \(describe(runs))")
    }
}

@MainActor @Test(.timeLimit(.minutes(1)), .serialized, arguments: [
    ("A", "C"), ("E", "C"), ("C", "C"), ("B", "C"), ("A", "A"), ("E", "E"), ("D", "B"),
]) func aClosedPaneTabFoldsAndTheOthersShareItsRoom(closing: String, active: String) async throws {
    let label = "close \(closing), active \(active)"
    let recording = try await recordInTime(active: active) { $0.close(closing) }
    dump(recording, as: "close-\(closing)-\(active)")
    let names = ["A", "B", "C", "D", "E"]
    #expect(recording.before.map(\.name) == names, "\(label): \(describe(recording.before))")
    #expect(recording.after.map(\.name) == names.filter { $0 != closing }, "\(label): \(describe(recording.after))")
    expectAnimated(recording, tab: closing, opening: false, label: label)
    expectEqualShares(recording.before, label: label)
    expectEqualShares(recording.after, label: label)
}

/// The other way round: a new tab opens out from its leading edge, the others narrowing to make room.
@MainActor @Test(.timeLimit(.minutes(1)), .serialized, arguments: [0, 2, 5])
func anOpenedPaneTabOpensOutAndTheOthersMakeRoom(at index: Int) async throws {
    let label = "open F at \(index)"
    let recording = try await recordInTime(active: "C") { $0.open("F", at: index) }
    dump(recording, as: "open-\(index)")
    var names = ["A", "B", "C", "D", "E"]
    #expect(recording.before.map(\.name) == names, "\(label): \(describe(recording.before))")
    names.insert("F", at: index)
    #expect(recording.after.map(\.name) == names, "\(label): \(describe(recording.after))")
    expectAnimated(recording, tab: "F", opening: true, label: label)
    expectEqualShares(recording.after, label: label)
}

/// Past 120 points a tab, the track's others go to their icons, all in view; it never scrolls.
@MainActor @Test(.timeLimit(.minutes(1)))
func aFullTrackShowsTheOthersAsIconsAndNeverScrolls() async throws {
    let names = ["A", "B", "C", "D", "E", "F", "G", "H", "I"]
    let recording = try await record(active: "H", ids: names) { $0.active = "I" }
    let label = "nine tabs"
    // Nine at 120 and 2 apart are wider than the track: all of them stay in view, in order, the
    // selected one titled and the others their icons alone.
    #expect(recording.after.map(\.name) == names, "\(label): \(describe(recording.after))")
    let others = recording.after.filter { $0.name != "I" }
    #expect(others.allSatisfy { abs($0.width - Int(CompactTabMetrics.iconTabWidth)) <= 2 }, "\(label): \(describe(recording.after))")
    #expect((recording.after.last?.width ?? 0) >= Int(CompactTabMetrics.minTrackTitledTabWidth), "\(label): \(describe(recording.after))")
}

/// The pane's strip as Raycast Agents draws its side panel's: a grey track, capsule tabs sharing it,
/// the selected one raised, "+" at its end. Drawn in a real window and written out to look at.
private struct TrackStripHost: View {
    let dark: Bool
    @FocusState private var editing: Bool
    var body: some View {
        CompactTabBar(newTabTitle: "New Tab", newTabHelp: "New Tab", newTab: {},
                      newTabItems: [CompactTabNewItem(id: "page", title: "Web Page", symbol: "globe") {}],
                      placement: .titleBar(height: 52, trailingInset: 12)) {
            EmptyView()
        } pill: { available in
            CompactTabPill(ids: ["changes", "files", "chat"], activeID: "changes", available: available,
                           maxTabWidth: CompactTabMetrics.maxStripTabWidth, select: { _ in }, move: { _, _ in }) { id, iconOnly in
                let (title, symbol) = id == "changes" ? ("Diff", "plus.forwardslash.minus") : id == "files" ? ("Files", "folder") : ("Chat", "bubble.left.and.bubble.right")
                CompactTabShell(label: title, placeholder: "", closeTitle: "Close \(title)", help: title, active: id == "changes",
                                closable: true, iconOnly: iconOnly, editable: false, text: .constant(""), editing: $editing,
                                moveHighlight: { _ in false }, submit: { false }, select: {}, close: {}) {
                    Image(systemName: symbol).font(.system(size: 13)).foregroundStyle(Theme.textTertiary)
                } accessories: { _ in EmptyView() }
            }
        } trailing: {
            EmptyView()
        } suggestions: {
            EmptyView()
        }
        .environment(\.compactTabStyle, .track)
        .frame(width: 560, height: 52)
        .background(Theme.paneBackground)
    }
}

@MainActor @Test func trackStripDrawsTabsInOneTrackWithPlusAtItsEnd() async throws {
    _ = NSApplication.shared
    let capture = unsafeBitCast(try #require(dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage")), to: StripCapture.self)
    for dark in [false, true] {
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 560, height: 52), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = NSHostingView(rootView: TrackStripHost(dark: dark))
        window.showAside()
        defer { window.close() }
        var drawn: NSBitmapImageRep?, background: CGFloat = 0, start: CGFloat = 0, end: CGFloat = 0
        // The track spans the row: something is drawn near both of its ends, at its middle. Looked at until it is,
        // as a busy machine draws the window late.
        for _ in 0..<50 {
            try await Task.sleep(for: .milliseconds(100))
            let image = try #require(capture(.null, CGWindowListOption.optionIncludingWindow.rawValue, UInt32(window.windowNumber), 1 << 0)?.takeRetainedValue())
            let bitmap = NSBitmapImageRep(cgImage: image)
            drawn = bitmap
            let scale = CGFloat(bitmap.pixelsWide) / 560
            let y = bitmap.pixelsHigh / 2
            background = bitmap.colorAt(x: 2, y: 2)!.usingColorSpace(.sRGB)!.brightnessComponent
            // In the track's own edge, between the row's 12pt margin and the selected tab.
            start = bitmap.colorAt(x: Int((12 + CompactTabMetrics.trackInset / 2) * scale), y: y)!.usingColorSpace(.sRGB)!.brightnessComponent
            end = bitmap.colorAt(x: Int(560 - 12 - 6) * Int(scale), y: y)!.usingColorSpace(.sRGB)!.brightnessComponent
            if abs(start - background) > 0.01, abs(end - background) > 0.005 { break }
        }
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("cascade-track-strip-\(dark ? "dark" : "light").png")
        try #require(drawn?.representation(using: .png, properties: [:])).write(to: path)
        print("Track strip: \(path.path)")
        #expect(abs(start - background) > 0.01, "dark=\(dark): the track starts at the row's start")
        #expect(abs(end - background) > 0.005, "dark=\(dark): the track reaches the row's end")
    }
}

