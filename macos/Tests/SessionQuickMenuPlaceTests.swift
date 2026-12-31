import AppKit
import XCTest
@testable import Cascade

/// XCTest, run apart from the others: it hands the app's events out while it waits.
@MainActor final class SessionQuickMenuPlaceTests: XCTestCase {
    /// The chat's quick menu hangs right under the toolbar's Chat button, its middle under the icon's, as far below the button as it stood
    /// from the edge, whether the pane beside the chat is open or not (shut, its toggle takes the corner and the button moves in).
    func testTheStripHangsUnderTheChatButton() async throws {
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

            let item = try XCTUnwrap(window.toolbar?.items.first { $0.itemIdentifier.rawValue == "agent-mode" }?.view)
            let bar = try XCTUnwrap(Self.find(IconSwitch.self, in: item))
            let button = page.convert(try XCTUnwrap(bar.frameInWindow(of: AgentView.chat.id)), from: nil)
            let terminal = page.convert(try XCTUnwrap(bar.frameInWindow(of: AgentView.terminal.id)), from: nil)
            XCTAssertEqual(terminal.maxX, button.minX, accuracy: 0.5, "the two segments side by side")
            let strip = SessionQuickMenu.place(NSSize(width: SessionQuickMenu.width, height: 100), in: page)
            XCTAssertEqual(strip.midX, button.midX, accuracy: 0.5, "open \(paneOpen): \(strip) under \(button)")
            XCTAssertEqual(strip.minY - button.maxY, SessionQuickMenu.below, accuracy: 0.5, "open \(paneOpen): \(strip) under \(button)")
            if paneOpen { XCTAssertEqual(button.maxY, -SessionQuickMenu.under, accuracy: 0.5, "the fallback's measure") }
        }
    }

    private final class Page: NSView { override var isFlipped: Bool { true } }
    private static func column(_ width: CGFloat) -> NSViewController {
        let controller = NSViewController()
        controller.view = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 300))
        return controller
    }
    private static func find<Found: NSView>(_ type: Found.Type, in view: NSView) -> Found? {
        view as? Found ?? view.subviews.lazy.compactMap { find(type, in: $0) }.first
    }
    private func wait(_ milliseconds: Int) async throws {
        for _ in 0..<max(1, milliseconds / 10) {
            while let event = NSApp.nextEvent(matching: .any, until: nil, inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
