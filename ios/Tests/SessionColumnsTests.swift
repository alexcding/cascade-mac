import SwiftUI
import Testing
import UIKit
@testable import Cascade

/// The list and the chat side by side, one over the other, or stacked, in a window that changes shape.
@MainActor struct SessionColumnsTests {
    private let app = AppCoordinator()
    private let directory: SessionDirectory
    private let window: UIWindow, root = UIViewController()
    private let host: UIHostingController<AnyView>

    private struct Screen: View {
        let directory: SessionDirectory
        @Environment(\.horizontalSizeClass) private var width
        var body: some View {
            SessionColumns(directory: directory) { Text("List") } detail: { Text("Chat") }
                .onChange(of: width == .regular, initial: true) { directory.stacked = width != .regular }
        }
    }

    init() throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        directory = SessionDirectory(macs: [], app: app, container: .live())
        host = UIHostingController(rootView: AnyView(Screen(directory: directory)))
        window = UIWindow(windowScene: scene)
        root.addChild(host)
        root.view.addSubview(host.view)
        // Of one size on every device: an iPhone's own is too narrow for two columns.
        host.view.frame = CGRect(x: 0, y: 0, width: 1000, height: 700)
        host.didMove(toParent: root)
        window.rootViewController = root
    }

    private func turn(_ width: UIUserInterfaceSizeClass) async throws {
        host.traitOverrides.horizontalSizeClass = width
        window.makeKeyAndVisible()
        try await settle()
    }
    private func settle() async throws {
        window.layoutIfNeeded()
        try await Task.sleep(for: .seconds(0.9))
    }
    private func columns() throws -> UISplitViewController {
        func find(_ controller: UIViewController) -> UISplitViewController? {
            controller as? UISplitViewController ?? controller.children.lazy.compactMap(find).first
        }
        return try #require(find(host))
    }

    @Test func aCompactWindowOpensOnTheChatAndGoesBackToTheList() async throws {
        defer { window.isHidden = true }
        try await turn(.compact)
        let columns = try columns()
        let navigation = try #require(columns.viewController(for: .primary) as? UINavigationController)
        #expect(columns.isCollapsed && !directory.sidebar)
        #expect(navigation.viewControllers.count == 2, "the chat is over the list")

        // As the back button does: the model hears of it.
        navigation.popViewController(animated: true)
        try await settle()
        #expect(directory.sidebar && navigation.viewControllers.count == 1)

        directory.sidebar = false
        try await settle()
        #expect(!directory.sidebar && navigation.viewControllers.count == 2)

        // A row tapped while the list still comes in.
        navigation.popViewController(animated: true)
        try await Task.sleep(for: .milliseconds(80))
        #expect(directory.sidebar)
        directory.sidebar = false
        try await settle()
        #expect(!directory.sidebar && navigation.viewControllers.count == 2)
    }

    /// A way back that is caught and sent on again: it was told of the list, and the chat is what stays.
    @Test func whatIsThereInTheEndCounts() async throws {
        defer { window.isHidden = true }
        try await turn(.compact)
        let navigation = try #require(columns().viewController(for: .primary) as? UINavigationController)
        let list = try #require(navigation.viewControllers.first), chat = try #require(navigation.topViewController)
        navigation.delegate?.navigationController?(navigation, willShow: list, animated: false)
        #expect(directory.sidebar)
        navigation.delegate?.navigationController?(navigation, didShow: chat, animated: true)
        #expect(!directory.sidebar)
        try await settle()
        #expect(!directory.sidebar && navigation.viewControllers.count == 2)
    }

    /// Over a tab a finger that goes sideways is for its page or its simulator.
    @Test func aTabKeepsTheSwipeInItsMiddle() async throws {
        defer { window.isHidden = true }
        let mac = PairedMac(id: "columns", name: "Studio", address: "studio.local:8010", token: "token")
        directory.sync([mac])
        app.focus(mac)
        try await turn(.compact)
        let navigation = try #require(columns().viewController(for: .primary) as? UINavigationController)
        let swipe = try #require(navigation.interactiveContentPopGestureRecognizer)
        #expect(swipe.isEnabled)
        let workspace = try #require(directory.active?.workspace)
        workspace.show(tab: nil)
        try await settle()
        #expect(!swipe.isEnabled && navigation.interactivePopGestureRecognizer?.isEnabled == true)
        workspace.showChat()
        try await settle()
        #expect(swipe.isEnabled)
    }

    @Test(arguments: [true, false]) func aWindowThatChangesShapeKeepsWhatItShows(list: Bool) async throws {
        defer { window.isHidden = true }
        try await turn(.regular)
        let columns = try columns()
        #expect(!columns.isCollapsed && columns.displayMode == .secondaryOnly)
        directory.sidebar = list
        try await settle()
        #expect(columns.displayMode == (list ? .oneOverSecondary : .secondaryOnly))

        try await turn(.compact)
        let navigation = try #require(columns.viewController(for: .primary) as? UINavigationController)
        #expect(columns.isCollapsed && directory.sidebar == list)
        #expect(navigation.viewControllers.count == (list ? 1 : 2))

        try await turn(.regular)
        #expect(!columns.isCollapsed && directory.sidebar == list)
        #expect(columns.displayMode == (list ? .oneOverSecondary : .secondaryOnly))
    }

    @Test func aWideWindowHasTheListBesideTheChat() async throws {
        defer { window.isHidden = true }
        try await turn(.regular)
        directory.split = true
        try await settle()
        let columns = try columns()
        #expect(directory.sidebar && columns.displayMode == .oneBesideSecondary)
        directory.sidebar = false
        try await settle()
        #expect(columns.displayMode == .secondaryOnly)
    }

    /// The list paints nothing of its own over the column's material.
    @Test func theColumnsMaterialShowsBehindTheList() async throws {
        defer { window.isHidden = true }
        try await turn(.regular)
        let navigation = try #require(columns().viewController(for: .primary) as? UINavigationController)
        #expect(navigation.viewControllers.first?.view.backgroundColor == .clear)
    }
}
