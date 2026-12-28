import AppKit
import Observation
import SwiftUI
import Testing
@testable import Cascade

@MainActor @Observable private final class PickerFixture {
    var choices: [WindowToolbarItem.Choice] = [
        .init(title: "Tabs", symbol: "rectangle.stack"),
        .init(title: "Diff", symbol: "plus.forwardslash.minus"),
    ]
    var selected = 0
    var label = "Panel"
}

@MainActor @Observable private final class PaneFixture {
    var open = false
}

@MainActor @Observable private final class SidebarFixture {
    var bell = false
}

@MainActor struct MainToolbarControllerTests {
    private let fixture = PickerFixture()
    private let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 300),
                                  styleMask: [.titled], backing: .buffered, defer: false)
    private let controller: MainToolbarController

    init() {
        let fixture = fixture
        controller = MainToolbarController {
            WindowToolbar(trailing: [.picker("mode-picker", label: fixture.label, choices: fixture.choices,
                                             selected: fixture.selected) { fixture.selected = $0 }])
        }
        window.isReleasedWhenClosed = false
        controller.window = window
    }

    private var group: NSToolbarItemGroup? {
        window.toolbar?.items.lazy.compactMap { $0 as? NSToolbarItemGroup }.first
    }

    private func settle(until done: () -> Bool) async throws {
        for _ in 0..<100 where !done() { try await Task.sleep(for: .milliseconds(10)) }
    }

    // Enabling a choice keeps the toolbar; offering another is a new one, since a group's choices
    // are fixed once it is made.
    @Test(.timeLimit(.minutes(1))) func pickerRebuildsOnlyForNewChoices() async throws {
        defer { window.close() }
        #expect(group?.subitems.map(\.label) == ["Tabs", "Diff"])
        let first = window.toolbar

        fixture.choices[1].enabled = false
        try await settle { group?.subitems[1].isEnabled == false }
        #expect(group?.subitems[1].isEnabled == false)
        #expect(window.toolbar === first)

        fixture.choices.append(.init(title: "Simulator", symbol: "iphone"))
        try await settle { window.toolbar !== first }
        #expect(window.toolbar !== first)
        #expect(group?.subitems.map(\.label) == ["Tabs", "Diff", "Simulator"])
        #expect(group?.subitems[1].isEnabled == false)
    }

    @Test(.timeLimit(.minutes(1))) func pickerSelectionFlowsBothWays() async throws {
        defer { window.close() }
        let group = try #require(group)
        #expect(group.selectedIndex == 0)

        group.selectedIndex = 1
        NSApp.sendAction(try #require(group.action), to: group.target, from: group)
        #expect(fixture.selected == 1)

        fixture.selected = 0
        try await settle { group.selectedIndex == 0 }
        #expect(group.selectedIndex == 0)
    }

    // A toggling picker is the system's segmented control: it can have nothing selected, a click
    // reports the segment clicked while the selection stays the description's, so clicking the
    // selected one turns it off, and new choices change it in place rather than the toolbar.
    @Test(.timeLimit(.minutes(1))) func aTogglingPickerReportsClicksAndCanSelectNone() async throws {
        let fixture = PickerFixture()
        fixture.selected = -1
        var clicks: [Int] = []
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let controller = MainToolbarController {
            WindowToolbar(trailing: [.picker("pane-picker", label: fixture.label, choices: fixture.choices,
                                             selected: fixture.selected, toggles: true) { clicks.append($0) }])
        }
        controller.window = window
        let control = try #require(Self.view("pane-picker", in: window) as? NSSegmentedControl)
        let toolbar = window.toolbar
        #expect(control.trackingMode == .selectOne && control.segmentCount == 2 && control.selectedSegment == -1)
        func click(_ segment: Int) throws {
            control.selectedSegment = segment
            NSApp.sendAction(try #require(control.action), to: control.target, from: control)
        }

        try click(1)
        #expect(clicks == [1] && control.selectedSegment == -1, "the description decides what is selected")
        fixture.selected = 1
        try await settle { control.selectedSegment == 1 }
        #expect(control.selectedSegment == 1)

        try click(1)
        #expect(clicks == [1, 1] && control.selectedSegment == 1)
        fixture.selected = -1
        try await settle { control.selectedSegment == -1 }
        #expect(control.selectedSegment == -1)

        fixture.choices.append(.init(title: "Simulator", symbol: "iphone"))
        try await settle { control.segmentCount == 3 }
        #expect(control.segmentCount == 3 && control.toolTip(forSegment: 2) == "Simulator")
        #expect(window.toolbar === toolbar && Self.view("pane-picker", in: window) === control, "changed in place")
    }

    // A choice with a selected colour draws its symbol in it while selected, as a coloured image
    // the control does not tint; deselected, and on choices with none, the toolbar's template.
    @Test(.timeLimit(.minutes(1))) func aTogglingPickerColoursItsSelectedSymbolOnlyWhenAsked() async throws {
        let fixture = PickerFixture()
        fixture.choices = [.init(title: "Terminal", symbol: "terminal", selectedColor: .labelColor),
                           .init(title: "Diff", symbol: "plus.forwardslash.minus")]
        fixture.selected = -1
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let controller = MainToolbarController {
            WindowToolbar(trailing: [.picker("pane-picker", label: fixture.label, choices: fixture.choices,
                                             selected: fixture.selected, toggles: true) { _ in }])
        }
        controller.window = window
        let control = try #require(Self.view("pane-picker", in: window) as? NSSegmentedControl)
        func template(_ segment: Int) -> Bool? { control.image(forSegment: segment)?.isTemplate }
        func drawn(_ segment: Int, _ symbol: String, color: NSColor? = nil) -> Bool {
            var expected = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            if let color { expected = expected?.withSymbolConfiguration(.init(paletteColors: [color])) }
            return control.image(forSegment: segment)?.tiffRepresentation == expected?.tiffRepresentation
        }
        #expect(template(0) == true && template(1) == true && drawn(0, "terminal"))

        fixture.selected = 0
        try await settle { template(0) == false }
        #expect(template(0) == false && template(1) == true && drawn(0, "terminal", color: .labelColor))
        fixture.selected = 1
        try await settle { template(0) == true }
        #expect(template(0) == true && template(1) == true && drawn(0, "terminal") && drawn(1, "plus.forwardslash.minus"))
    }

    @Test(.timeLimit(.minutes(1))) func pickerTakesANewLabelInPlace() async throws {
        defer { window.close() }
        let group = try #require(group)
        let first = window.toolbar
        #expect(group.label == "Panel")

        fixture.label = "Shown"
        try await settle { group.label == "Shown" }
        #expect(group.label == "Shown")
        #expect(window.toolbar === first)
    }

    // A wide title before the middle and a narrow control after it: the middle still sits at the
    // centre of the screen's column, not pushed right by half the difference.
    @Test(.timeLimit(.minutes(1))) func middleIsCentredInTheScreenColumn() async throws {
        let window = Self.splitWindow()
        defer { window.close() }
        let controller = MainToolbarController {
            WindowToolbar(leading: [WindowToolbarItem("title", style: .plain) { Color.clear.frame(width: 300, height: 20) }],
                          center: [WindowToolbarItem("agent") { Color.clear.frame(width: 120, height: 20) }],
                          trailing: [WindowToolbarItem("mode") { Color.clear.frame(width: 40, height: 20) }])
        }
        controller.window = window
        window.moveAside(); window.orderFront(nil)
        let column = try #require(Self.column(of: window))
        func offset() -> CGFloat? {
            guard let agent = Self.view("agent", in: window), agent.frame.width > 0 else { return nil }
            return agent.convert(agent.bounds, to: nil).midX - column.convert(column.bounds, to: nil).midX
        }
        try await settle { offset().map { abs($0) < 2 } ?? false }
        #expect(try abs(#require(offset())) < 2)

        // The title is told of the free width up to the middle, less a gap, to draw into.
        let title = try #require(Self.view("title", in: window))
        let agent = try #require(Self.view("agent", in: window))
        let free = agent.convert(agent.bounds, to: nil).minX - title.convert(title.bounds, to: nil).maxX
        try await settle { controller.room.afterLeading > 0 }
        #expect(abs(controller.room.afterLeading - (free - 20)) < 2)

        // A wider window moves the column's centre; the middle follows it.
        window.setContentSize(NSSize(width: 1500, height: 300))
        try await settle { offset().map { abs($0) < 2 } ?? false }
        #expect(try abs(#require(offset())) < 2)
    }

    // With no middle, and a picker after the title that hosts no view of its own, the title is
    // still told of the free width up to the picker.
    @Test(.timeLimit(.minutes(1))) func roomReachesAPickerWithNoMiddle() async throws {
        let window = Self.splitWindow()
        defer { window.close() }
        let fixture = fixture
        let controller = MainToolbarController {
            WindowToolbar(leading: [WindowToolbarItem("title", style: .plain) { Color.clear.frame(width: 100, height: 20) }],
                          trailing: [.picker("mode-picker", label: fixture.label, choices: fixture.choices,
                                             selected: fixture.selected) { fixture.selected = $0 }])
        }
        controller.window = window
        window.moveAside(); window.orderFront(nil)
        try await settle { controller.room.afterLeading > 0 }
        // The column is 1000 wide; the title and the picker take a few hundred of it at most.
        #expect(controller.room.afterLeading > 500)
    }

    // The project before a session's name has its own room, and the name no more than its words: with room to
    // spare the whole is as wide as it asks to be, so neither has been cut nor stretched.
    @Test func aSessionsTitleLeavesItsProjectRoom() {
        let title = NSHostingController(rootView: PageTitle(project: "cascade-mac", title: "Fix login"))
        let alone = NSHostingController(rootView: PageTitle(title: "Fix login"))
        let offered = NSSize(width: 300, height: 40)
        let whole = title.sizeThatFits(in: offered).width, name = alone.sizeThatFits(in: offered).width
        #expect(abs(whole - title.view.fittingSize.width) < 1 && whole < 300, "\(whole)")
        #expect(whole > name + 60, "\(whole) \(name)")
    }

    // A title has the width it asks for while there is room, its limit at most, and gives way before the
    // items after it do: they stay in the toolbar, beside a title cut short.
    @Test(.timeLimit(.minutes(1)), arguments: [3, 60, 400]) func aTitleIsCutOnlyWhereThereIsNoRoom(letters: Int) async throws {
        let window = Self.splitWindow()
        defer { window.close() }
        let text = String(repeating: "n", count: letters)
        let controller = MainToolbarController {
            WindowToolbar(leading: [.title(text)], trailing: [WindowToolbarItem("mode", style: .plain) { Color.clear.frame(width: 80, height: 20) }])
        }
        controller.window = window
        window.moveAside(); window.orderFront(nil)
        let whole = NSHostingView(rootView: PageTitle(title: text)).fittingSize.width
        #expect(whole <= PageTitle<EmptyView>.maxWidth + PageTitle<EmptyView>.leadingInset)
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
            WindowToolbar(sidebar: [WindowToolbarItem("new-task") { Color.clear.frame(width: 20, height: 20) }],
                          leading: [WindowToolbarItem("title", style: .plain) { Color.clear.frame(width: 100, height: 20) }])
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
            WindowToolbar(sidebar: state.bell ? [WindowToolbarItem("new-task") { Color.clear.frame(width: 20, height: 20) }] : [],
                          leading: [WindowToolbarItem("title", style: .plain) { Color.clear.frame(width: 100, height: 20) }])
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
            WindowToolbar(leading: [WindowToolbarItem("title", style: .plain) { Color.clear.frame(width: 100, height: 20) }],
                          pane: pane.open
                            ? [WindowToolbarItem("pane-bar", style: .fill) { Color.clear }, WindowToolbarItem("pane-toggle") { Color.clear.frame(width: 20, height: 20) }]
                            : [WindowToolbarItem("pane-toggle") { Color.clear.frame(width: 20, height: 20) }])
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

