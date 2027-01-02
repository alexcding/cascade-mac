import AppKit
import XCTest
@testable import Cascade

/// XCTest, run apart from the others: it hands the app's events out while it waits.
@MainActor final class SessionQuickMenuPlaceTests: XCTestCase {
    /// The chat's quick menu hangs right under the toolbar's pane toggle, its middle under the icon's, with the pane shut; with it open the
    /// toggle stands over the pane, and the strip at the chat's trailing edge, as far below the toolbar's buttons.
    func testTheStripHangsUnderThePaneToggle() async throws {
        for paneOpen in [true, false] {
            let controller = MainToolbarController {
                WindowToolbar(leading: [.title("Session")], trailing: [.agentMode(showsChat: true, of: 1) { _ in }],
                              pane: [.paneControls([.init(id: "pane-visibility", label: "Pane", symbol: "sidebar.right", width: 44) {}])])
            }
            let split = NSSplitViewController(), chat = NSViewController(), page = Page()
            chat.view = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 300))
            chat.view.addSubview(page)
            let pane = NSSplitViewItem(inspectorWithViewController: Self.column(300))
            for item in [NSSplitViewItem(sidebarWithViewController: Self.column(200)), NSSplitViewItem(viewController: chat), pane] { split.addSplitViewItem(item) }
            pane.isCollapsed = !paneOpen
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 400),
                                  styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.titleVisibility = .hidden
            window.contentViewController = split
            window.setContentSize(NSSize(width: 1100, height: 400))
            controller.window = window
            window.showInSight()
            defer { window.close() }
            try await wait(800)
            // As the screen's column places a page: under the toolbar.
            page.frame = chat.view.safeAreaRect

            let item = try XCTUnwrap(window.toolbar?.items.first { $0.itemIdentifier.rawValue == "pane-controls" }?.view)
            let toggle = try XCTUnwrap(Self.find(identifier: SessionQuickMenu.toggleIdentifier, in: item))
            let button = page.convert(toggle.convert(toggle.bounds, to: nil), from: nil)
            let strip = SessionQuickMenu.place(NSSize(width: SessionQuickMenu.width, height: 100), in: page)
            let edge = page.bounds.width - SessionQuickMenu.trailing
            if paneOpen {
                XCTAssertGreaterThan(button.minX, page.bounds.maxX, "the toggle stands over the pane")
                XCTAssertEqual(strip.maxX, edge, accuracy: 0.5, "\(strip) at the chat's edge")
            } else {
                XCTAssertEqual(strip.midX, min(button.midX, edge - strip.width / 2), accuracy: 0.5, "\(strip) under \(button)")
                XCTAssertLessThan(abs(strip.midX - button.midX), 8, "\(strip) under \(button)")
            }
            XCTAssertEqual(strip.minY, SessionQuickMenu.top, accuracy: 0.5, "open \(paneOpen): on the toolbar's line")
        }
    }

    private final class Page: NSView { override var isFlipped: Bool { true } }
    private static func column(_ width: CGFloat) -> NSViewController {
        let controller = NSViewController()
        controller.view = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 300))
        return controller
    }
    private static func find(identifier: String, in view: NSView) -> NSView? {
        view.accessibilityIdentifier() == identifier ? view : view.subviews.lazy.compactMap { find(identifier: identifier, in: $0) }.first
    }
    private func wait(_ milliseconds: Int) async throws {
        for _ in 0..<max(1, milliseconds / 10) {
            while let event = NSApp.nextEvent(matching: .any, until: nil, inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
