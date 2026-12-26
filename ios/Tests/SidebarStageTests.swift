import SwiftUI
import Testing
import UIKit
@testable import Cascade

@MainActor struct SidebarStageTests {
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
