import AppKit
import Observation
import Testing
@testable import Cascade

@MainActor @Observable private final class PaneFixture {
    var open = false
}

@MainActor @Observable private final class SidebarFixture {
    var bell = false
}

@MainActor struct MainToolbarControllerTests {
    private func settle(until done: () -> Bool) async throws {
        for _ in 0..<100 where !done() { try await Task.sleep(for: .milliseconds(10)) }
    }

    // The project before a session's name has its own room, and the name no more than its words. Short of room, the
    // project gives way first.
    @Test func aSessionsTitleLeavesItsProjectRoom() throws {
        let title = PageTitle(), alone = PageTitle()
        title.project = "cascade-mac"
        title.title = "Fix login"
        alone.title = "Fix login"
        #expect(title.wholeWidth > alone.wholeWidth + 60)
        func label(_ text: String) throws -> NSTextField {
            func find(_ view: NSView) -> NSTextField? { (view as? NSTextField).flatMap { $0.stringValue == text ? $0 : nil } ?? view.subviews.lazy.compactMap(find).first }
            return try #require(find(title))
        }
        let project = try label("cascade-mac"), name = try label("Fix login")
        func whole(_ label: NSTextField) -> Bool { label.frame.width >= label.intrinsicContentSize.width - 1 }
        title.frame = NSRect(x: 0, y: 0, width: 400, height: 30)
        title.layoutSubtreeIfNeeded()
        #expect(whole(project) && whole(name), "\(project.frame) \(name.frame)")
        let end = title.convert(project.bounds, from: project).maxX, start = title.convert(name.bounds, from: name).minX
        #expect(start > end && start - end < 24, "no gap but the slash: \(end) \(start)")
        title.frame.size.width = title.wholeWidth - 40
        title.layoutSubtreeIfNeeded()
        #expect(!whole(project) && whole(name), "\(project.frame) \(name.frame)")
    }

    // A title has the width it asks for while there is room, its limit at most, and gives way before the
    // items after it do: they stay in the toolbar, beside a title cut short.
    @Test(.timeLimit(.minutes(1)), arguments: [3, 60, 400]) func aTitleIsCutOnlyWhereThereIsNoRoom(letters: Int) async throws {
        let window = Self.splitWindow()
        defer { window.close() }
        let text = String(repeating: "n", count: letters)
        let controller = MainToolbarController {
            WindowToolbar(leading: [.title(text)], trailing: [WindowToolbarItem("mode", style: .plain) { Self.block(80) }])
        }
        controller.window = window
        window.moveAside(); window.orderFront(nil)
        let measured = PageTitle()
        measured.title = text
        let whole = measured.wholeWidth
        #expect(whole <= PageTitle.maxWidth + PageTitle.leadingInset)
        func frame(_ id: String) -> NSRect? {
            // The title stands at the start of the room it is given.
            Self.view(id, in: window).map { id == "title" ? $0.subviews.first ?? $0 : $0 }.map { $0.convert($0.bounds, to: nil) }
        }
        for width in [1200.0, 700, 1200] {
            window.setContentSize(NSSize(width: width, height: 300))
            try await Task.sleep(for: .milliseconds(200))
            window.layoutIfNeeded()
            let title = try #require(frame("title")), mode = try #require(frame("mode"))
            #expect(window.toolbar?.visibleItems?.contains { $0.itemIdentifier.rawValue == "mode" } == true)
            #expect(title.maxX <= mode.minX, "\(title) \(mode)")
            if title.minX + whole < mode.minX - 40 { #expect(abs(title.width - whole) < 2, "\(title) of \(whole)") }
            else { #expect(mode.minX - title.maxX < 60, "\(title) \(mode)") }
        }
    }

    // The sidebar's toggle leads, after the traffic lights, and its own items (New Task's compose
    // button) sit at its trailing edge, against the divider, after the section's slack.
    @Test(.timeLimit(.minutes(1))) func sidebarItemsSitAgainstTheDivider() async throws {
        let window = Self.splitWindow()
        defer { window.close() }
        let controller = MainToolbarController {
            WindowToolbar(sidebar: [WindowToolbarItem("new-task") { Self.block(20) }],
                          leading: [WindowToolbarItem("title", style: .plain) { Self.block(100) }])
        }
        controller.window = window
        window.moveAside(); window.orderFront(nil)
        let ids = window.toolbar?.items.map(\.itemIdentifier.rawValue) ?? []
        #expect(Array(ids.prefix(5)) == ["sidebar-toggle", NSToolbarItem.Identifier.flexibleSpace.rawValue, "new-task",
                                         NSToolbarItem.Identifier.sidebarTrackingSeparator.rawValue, "title"])
    }

    // With the sidebar collapsed its section is the toggle alone, still first and still the window's
    // split view controller's, and New Task coming back is put in against the divider, in place.
    @Test(.timeLimit(.minutes(1))) func aCollapsedSidebarKeepsItsToggleFirst() async throws {
        let window = Self.splitWindow()
        defer { window.close() }
        let state = SidebarFixture()
        let controller = MainToolbarController {
            WindowToolbar(sidebar: state.bell ? [WindowToolbarItem("new-task") { Self.block(20) }] : [],
                          leading: [WindowToolbarItem("title", style: .plain) { Self.block(100) }])
        }
        controller.window = window
        window.moveAside(); window.orderFront(nil)
        let toolbar = try #require(window.toolbar)
        func ids() -> [String] { toolbar.items.map(\.itemIdentifier.rawValue) }
        #expect(Array(ids().prefix(4)) == ["sidebar-toggle", NSToolbarItem.Identifier.flexibleSpace.rawValue,
                                           NSToolbarItem.Identifier.sidebarTrackingSeparator.rawValue, "title"])
        let toggle = try #require(toolbar.items.first)
        #expect(toggle.target === window.contentViewController)
        state.bell = true
        try await settle { ids().contains("new-task") }
        #expect(window.toolbar === toolbar)
        #expect(toolbar.items.first === toggle)
        #expect(Array(ids().prefix(4)) == ["sidebar-toggle", NSToolbarItem.Identifier.flexibleSpace.rawValue, "new-task",
                                           NSToolbarItem.Identifier.sidebarTrackingSeparator.rawValue])
    }

    // The pane opening adds its tabs to the toolbar and shutting takes them out. The toolbar is
    // edited in place: the same toolbar, the title's item and view untouched, so nothing but the
    // pane's section moves.
    @Test(.timeLimit(.minutes(1))) func paneTabsComeAndGoInPlace() async throws {
        let window = Self.splitWindow(inspector: true)
        defer { window.close() }
        let pane = PaneFixture()
        let controller = MainToolbarController {
            WindowToolbar(leading: [WindowToolbarItem("title", style: .plain) { Self.block(100) }],
                          pane: pane.open
                            ? [WindowToolbarItem("pane-bar", style: .plain) { Self.block(200) }, WindowToolbarItem("pane-toggle") { Self.block(20) }]
                            : [WindowToolbarItem("pane-toggle") { Self.block(20) }])
        }
        controller.window = window
        window.moveAside(); window.orderFront(nil)
        let toolbar = try #require(window.toolbar)
        let title = try #require(Self.view("title", in: window))
        func ids() -> [String] { window.toolbar?.items.map(\.itemIdentifier.rawValue) ?? [] }
        #expect(!ids().contains("pane-bar"))

        pane.open = true
        try await settle { ids().contains("pane-bar") }
        #expect(ids().suffix(2) == ["pane-bar", "pane-toggle"], "the pane's own items, its toggle among them, at the window's edge")
        #expect(window.toolbar === toolbar)
        #expect(Self.view("title", in: window) === title)

        pane.open = false
        try await settle { !ids().contains("pane-bar") }
        #expect(ids().suffix(1) == ["pane-toggle"])
        #expect(window.toolbar === toolbar)
        #expect(Self.view("title", in: window) === title)
    }

    private static func block(_ width: CGFloat) -> NSView {
        let view = NSView()
        view.widthAnchor.constraint(equalToConstant: width).isActive = true
        view.heightAnchor.constraint(equalToConstant: 20).isActive = true
        return view
    }

    private static func splitWindow(inspector: Bool = false, paneWidth: CGFloat = 300) -> NSWindow {
        let split = NSSplitViewController()
        split.addSplitViewItem(NSSplitViewItem(sidebarWithViewController: NSViewController.sized(width: 200)))
        split.addSplitViewItem(NSSplitViewItem(viewController: NSViewController.sized(width: 1000)))
        if inspector {
            let pane = NSSplitViewItem(inspectorWithViewController: NSViewController.sized(width: paneWidth))
            pane.minimumThickness = paneWidth
            split.addSplitViewItem(pane)
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 300),
                              styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.titleVisibility = .hidden
        window.contentViewController = split
        window.setContentSize(NSSize(width: 1200, height: 300))
        return window
    }

    private static func column(of window: NSWindow) -> NSView? {
        (window.contentViewController as? NSSplitViewController)?.splitViewItems.last?.viewController.view
    }

    private static func view(_ id: String, in window: NSWindow) -> NSView? {
        window.toolbar?.items.first { $0.itemIdentifier.rawValue == id }?.view.flatMap { $0.window === window ? $0 : nil }
    }
}

private extension NSViewController {
    static func sized(width: CGFloat) -> NSViewController {
        let controller = NSViewController()
        controller.view = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 300))
        return controller
    }
}

