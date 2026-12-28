import AppKit
import XCTest
@testable import Cascade

/// XCTest, run apart from the others: it hands the app's events out while it waits.
@MainActor final class PaneControlsTests: XCTestCase {
    @Observable @MainActor final class Shown { var open = false }

    /// Going to a session whose pane is open puts its buttons in the toolbar where they stay: nothing slides.
    func testThePanesButtonsComeAndGoWithoutSliding() async throws {
        let shown = Shown()
        func button(_ id: String, _ symbol: String) -> PaneControls.Button { .init(id: id, label: id, symbol: symbol, width: 44) {} }
        let controller = MainToolbarController {
            let toggle = button("pane-visibility", "sidebar.right")
            return WindowToolbar(leading: [.title("Session")], pane: [.paneControls(shown.open
                ? [button("pane-new-tab", "plus"), button("pane-maximize", "arrow.up.left.and.arrow.down.right"), toggle] : [toggle])])
        }
        let split = NSSplitViewController()
        for item in [NSSplitViewItem(sidebarWithViewController: Self.column(200)), NSSplitViewItem(viewController: Self.column(500)),
                     NSSplitViewItem(inspectorWithViewController: Self.column(300))] { split.addSplitViewItem(item) }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 300),
                              styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.titleVisibility = .hidden
        window.contentViewController = split
        window.setContentSize(NSSize(width: 1100, height: 300))
        controller.window = window
        window.showInSight()
        defer { window.close() }
        try await wait(700)
        let item = try XCTUnwrap(window.toolbar?.items.last), view = try XCTUnwrap(item.view?.subviews.first as? PaneControls)
        for open in [true, false, true] {
            shown.open = open
            var seen: [CGRect] = []
            for _ in 0..<60 {
                try await wait(10)
                let now = Self.onScreen(view)
                if seen.last != now { seen.append(now) }
            }
            // As it was, then as it is: no place between the two.
            XCTAssertTrue(seen.count <= 2, "\(open): \(seen)")
            XCTAssertTrue(window.toolbar?.items.last === item)
            XCTAssertEqual(view.arrangedSubviews.filter { !$0.isHidden }.map { $0.accessibilityIdentifier() },
                           open ? ["pane-new-tab", "pane-maximize", "pane-visibility"] : ["pane-visibility"])
        }
    }

    /// With every column at its narrowest, no button is left to the toolbar's overflow menu, where a view of our own has nothing to show.
    func testTheButtonsFitTheNarrowestWindow() async throws {
        let shown = Shown()
        func button(_ id: String, _ symbol: String, _ width: CGFloat) -> PaneControls.Button { .init(id: id, label: id, symbol: symbol, width: width) {} }
        let controller = MainToolbarController {
            let toggle = button("pane-visibility", "sidebar.right", PaneControls.toggleWidth)
            return WindowToolbar(leading: [.title(String(repeating: "A long session title ", count: 8))], trailing: [.agentMode(showsChat: false, of: 1) { _ in }],
                                 pane: [.paneControls(shown.open ? [button("pane-new-tab", "plus", PaneControls.newTabWidth),
                                                                    button("pane-maximize", "arrow.up.left.and.arrow.down.right", PaneControls.maximizeWidth), toggle] : [toggle])])
        }
        let split = NSSplitViewController(), metrics = MainWindowMetrics.self
        let sidebar = NSSplitViewItem(sidebarWithViewController: Self.column(metrics.sidebarMin)), pane = NSSplitViewItem(inspectorWithViewController: Self.column(metrics.paneMin))
        let screen = NSSplitViewItem(viewController: Self.column(metrics.contentMin))
        for (item, least) in [(sidebar, metrics.sidebarMin), (screen, metrics.contentMin), (pane, metrics.paneMin)] { item.minimumThickness = least; split.addSplitViewItem(item) }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 910, height: 300),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.titleVisibility = .hidden
        window.contentViewController = split
        controller.window = window
        window.showInSight()
        defer { window.close() }
        for (open, width) in [(true, metrics.sidebarMin + metrics.contentMin + metrics.paneMin), (false, 760), (false, metrics.sidebarMin + metrics.contentMin)] {
            shown.open = open
            pane.isCollapsed = !open
            window.setContentSize(NSSize(width: width, height: 300))
            try await wait(500)
            let hidden = try XCTUnwrap(window.toolbar).items.filter { $0.view != nil && !$0.isVisible }.map(\.itemIdentifier.rawValue)
            XCTAssertEqual(hidden, [], "open \(open), \(window.frame.width) wide")
        }
    }

    /// The Terminal / Chat switch: its icons stand still as the glass goes from one to the other, and it is there at once for another session.
    func testTheSwitchSlidesUnderItsIconsAndOnlyForAPick() async throws {
        func show(_ chat: Bool, of session: Int, in view: NSView) { WindowToolbarItem.agentMode(showsChat: chat, of: session) { _ in }.content?.update(view) }
        let view = try XCTUnwrap(WindowToolbarItem.agentMode(showsChat: false, of: 1) { _ in }.content).make()
        show(false, of: 1, in: view)
        let window = NSWindow.aside(view, width: 93.5, height: 36)
        defer { window.close() }
        try await wait(50)
        let glass = try XCTUnwrap(view.first(NSGlassEffectView.self)), terminal = try XCTUnwrap(view.button("agent-mode-terminal")), chat = try XCTUnwrap(view.button("agent-mode-chat"))
        func place(_ shown: NSView) -> NSRect { shown.convert(shown.bounds, to: view) }

        show(true, of: 1, in: view)
        XCTAssertEqual(place(glass), place(terminal), "a pick slides from where it was")
        var seen: Set<CGFloat> = []
        for _ in 0..<60 {
            try await wait(10)
            seen.insert(place(glass).minX)
            for button in [terminal, chat] {
                let icon = try XCTUnwrap(glass.contentView?.first(NSImageView.self) { $0.image == button.image })
                XCTAssertEqual(place(icon).minX, place(button).minX, accuracy: 0.5)
                XCTAssertTrue(icon.superview?.layer?.animationKeys()?.isEmpty != false, "nothing moves them but the glass's own step")
            }
        }
        XCTAssertTrue(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || seen.count > 3, "\(seen)")
        XCTAssertEqual(place(glass), place(chat))
        XCTAssertEqual(chat.contentTintColor, .clear)

        show(false, of: 2, in: view)
        XCTAssertEqual(place(glass), place(terminal), "another session's is there at once")
        show(true, of: 2, in: view)
        try await wait(50)
        show(false, of: 1, in: view)
        XCTAssertEqual(place(glass), place(terminal), "in the middle of a slide too")
        try await wait(400)
        XCTAssertEqual(place(glass), place(terminal))
        XCTAssertEqual(terminal.contentTintColor, .clear)
    }

    private static func column(_ width: CGFloat) -> NSViewController {
        let controller = NSViewController()
        controller.view = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 300))
        return controller
    }
    private func wait(_ milliseconds: Int) async throws {
        for _ in 0..<max(1, milliseconds / 10) {
            while let event = NSApp.nextEvent(matching: .any, until: nil, inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    /// Where the view is drawn now, each layer over it as its animation has it.
    private static func onScreen(_ view: NSView) -> CGRect {
        guard var layer = view.layer else { return .null }
        var rect = (layer.presentation() ?? layer).bounds
        while let parent = layer.superlayer {
            let now = layer.presentation() ?? layer
            rect = rect.offsetBy(dx: now.frame.minX - now.bounds.minX, dy: now.frame.minY - now.bounds.minY)
            layer = parent
        }
        return rect.integral
    }
}
