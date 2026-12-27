import SwiftUI
import Testing
import UIKit
@testable import Cascade

@MainActor struct SidebarStageTests {
    @Test func theBlurFillsTheWindowEvenWithOneTask() throws {
        let scene = try #require(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        let stage = SidebarStage(open: .constant(true), listed: true, chat: Text("Chat"),
                                 list: ScrollView { Text("One task") }, bar: Color.clear.frame(height: 60))
        let host = UIHostingController(rootView: stage.ignoresSafeArea())
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        window.layoutIfNeeded()
        let controller = try #require(host.children.first)
        let blur = try #require(controller.view.subviews.first { $0 is ProgressiveBlurView })
        #expect(blur.convert(blur.bounds, to: window) == window.bounds)
    }

    @Test func theListIsThereOnlyWhileItIsSeen() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let stage = SidebarStageController(chat: Color.white, list: Color.clear, bar: Color.clear.frame(height: 60), open: false)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = stage
        window.makeKeyAndVisible()
        #expect(stage.list.view.window == nil && stage.chat.view.isUserInteractionEnabled)

        stage.show(true)
        #expect(stage.list.view.window != nil && !stage.chat.view.isUserInteractionEnabled)
        try await Task.sleep(for: .seconds(0.8))
        #expect(stage.list.view.convert(CGPoint.zero, to: window) == .zero, "it comes to the screen's own edge")

        // Sent back and called again on its way: the first way's end takes nothing away.
        stage.show(false)
        try await Task.sleep(for: .seconds(0.05))
        stage.show(true)
        try await Task.sleep(for: .seconds(0.8))
        #expect(stage.list.view.window != nil)

        stage.show(false)
        try await Task.sleep(for: .seconds(0.8))
        #expect(stage.list.view.window == nil && stage.bar.view.window == nil && stage.chat.view.isUserInteractionEnabled)

        stage.still = true
        stage.show(true)
        #expect(stage.list.view.window != nil)
        stage.show(false)
        #expect(stage.list.view.window == nil, "with less motion it is there and gone at once")
    }

    /// The blur comes before the list and goes after it.
    @Test func itGoesAsItCameInTheOtherOrder() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let stage = SidebarStageController(chat: Color.white, list: Color.clear, bar: Color.clear.frame(height: 60), open: true)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = stage
        window.makeKeyAndVisible()
        let blur = try #require(stage.view.subviews.lazy.compactMap { $0 as? ProgressiveBlurView }.first?.parts.first)
        let list = try #require(stage.list.view.superview?.layer)
        /// How far out each is seen.
        func seen() throws -> (blur: CGFloat, list: CGFloat) {
            let radius = try #require(blur.layer.presentation()?.value(forKeyPath: blur.path) as? CGFloat)
            let x = try #require(list.presentation()?.value(forKeyPath: "transform.translation.x") as? CGFloat)
            return (radius / blur.at(1), 1 + x / (window.bounds.width / 3))
        }
        try await Task.sleep(for: .seconds(0.2))
        for open in [false, true] {
            stage.show(open)
            try await Task.sleep(for: .seconds(0.1))
            let now = try seen()
            #expect(now.list > 0 && now.list < 1 && now.blur > now.list + 0.02, "\(open ? "opening" : "closing"): \(now)")
            try await Task.sleep(for: .seconds(1))
            #expect((stage.list.view.window != nil) == open)
        }
    }

    /// The screen's size may change with the list open, as it does for the pictures the system takes of an app put away.
    @Test(arguments: [true, false]) func theChatHasAllOfTheScreenWheneverItsSizeChanged(opened: Bool) async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let stage = SidebarStageController(chat: Color.white, list: ScrollView { Text("One task") }, bar: Color.clear.frame(height: 60), open: opened)
        stage.still = true
        let window = UIWindow(windowScene: scene), whole = window.bounds.size
        window.rootViewController = stage
        window.makeKeyAndVisible()
        for size in [CGSize(width: whole.height, height: whole.width), CGSize(width: whole.width / 2, height: whole.height / 2), whole] {
            stage.show(true)
            window.bounds.size = size
            window.layoutIfNeeded()
            #expect(stage.list.view.convert(CGPoint.zero, to: window) == .zero && stage.list.view.bounds.size == size)
            let blur = try #require(stage.view.subviews.first { $0 is ProgressiveBlurView })
            let effect = try #require(blur.subviews.first { $0 is UIVisualEffectView })
            #expect(effect.convert(effect.bounds, to: window) == window.bounds)
            #expect(!stage.chat.view.isUserInteractionEnabled)
            stage.show(false)
            window.layoutIfNeeded()
            #expect(stage.chat.view.convert(stage.chat.view.bounds, to: window) == CGRect(origin: .zero, size: size))
        }
    }

    @Test func theBlurOutlastsAChangeOfLook() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene), blur = ProgressiveBlurView(frame: scene.effectiveGeometry.coordinateSpace.bounds)
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        window.rootViewController?.view.addSubview(blur)
        blur.out = 1
        for look in [UIUserInterfaceStyle.light, .dark, .light] {
            window.overrideUserInterfaceStyle = look
            try await Task.sleep(for: .seconds(0.5))
            let part = try #require(blur.parts.first)
            #expect(part.path == "filters.variableBlur.inputRadius")
            #expect(part.layer.value(forKeyPath: part.path) as? CGFloat == part.at(1))
        }
    }
}
