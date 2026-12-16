import AppKit

/// Your own clicks, keys and scrolls in the app while voice control is on, so the agent stops when
/// you take over (Skydive's `PhysicalInputMonitor`). Only the app's own events, seen as they arrive:
/// no permission is needed, and nothing is held back. The agent's own actions post no events (they
/// go through accessibility and the pages' scripts), so anything seen here is yours. The debug
/// panel is not the app's work, and clicks in it are left out.
@MainActor final class UserInputWatch {
    private var monitor: Any?

    func start(_ acted: @escaping @MainActor (_ escape: Bool) -> Void) {
        stop()
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown, .scrollWheel]) { event in
            if event.window?.identifier?.rawValue != VoiceDebugPanel.identifier {
                acted(event.type == .keyDown && event.keyCode == 53)
            }
            return event
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}
