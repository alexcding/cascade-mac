import AppKit
import Observation
@preconcurrency import ScreenCaptureKit

/// A selection lasts at most one live call. Choosing a display captures no pixels.
@MainActor @Observable final class VoiceDesktop: NSObject, SCContentSharingPickerObserver {
    private(set) var choosing = false
    private(set) var selection: UUID?
    private(set) var failed = false
    @ObservationIgnored private var filter: SCContentFilter?
    @ObservationIgnored private var previous: SCContentSharingPickerConfiguration?
    @ObservationIgnored private var preparing: Task<Void, Never>?

    /// Use existing screen access only. Otherwise the system picker grants access
    /// to the source the person chooses for this call.
    func start() {
        guard !choosing, selection == nil, VoicePictures.allowed else { return }
        guard CGPreflightScreenCaptureAccess(),
              let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }),
              let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        else { choose(); return }
        failed = false
        choosing = true
        let displayID = number.uint32Value
        preparing = Task { [weak self] in
            let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let self, !Task.isCancelled, self.choosing else { return }
            self.preparing = nil
            self.choosing = false
            guard VoicePictures.allowed else { return }
            guard let display = content?.displays.first(where: { $0.displayID == displayID }) else {
                self.choose()
                return
            }
            self.filter = SCContentFilter(display: display, excludingWindows: [])
            self.selection = UUID()
        }
    }

    func choose() {
        guard !choosing, selection == nil, VoicePictures.allowed else { return }
        failed = false
        choosing = true
        let picker = SCContentSharingPicker.shared
        previous = picker.defaultConfiguration
        var configuration = SCContentSharingPickerConfiguration()
        configuration.allowedPickerModes = [.singleWindow, .singleDisplay]
        configuration.allowsChangingSelectedContent = false
        picker.defaultConfiguration = configuration
        picker.add(self)
        picker.isActive = true
        picker.present()
    }

    func stop() {
        guard choosing || selection != nil else { return }
        preparing?.cancel()
        preparing = nil
        choosing = false
        selection = nil
        filter = nil
        guard let previous else { return }
        let picker = SCContentSharingPicker.shared
        picker.remove(self)
        picker.defaultConfiguration = previous
        self.previous = nil
        picker.isActive = false
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        Task { @MainActor in if self.choosing { self.stop() } }
    }

    nonisolated func contentSharingPickerStartDidFailWithError(_ error: Error) {
        Task { @MainActor in
            guard self.choosing else { return }
            self.stop()
            self.failed = true
        }
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for stream: SCStream?) {
        Task { @MainActor in
            guard self.choosing else { return }
            self.filter = filter
            self.selection = UUID()
            self.choosing = false
        }
    }

    /// A fresh still for each explicit request. Recheck consent after the asynchronous capture.
    func picture(for id: UUID) async -> VoicePicture? {
        guard selection == id, let filter, VoicePictures.allowed else { return nil }
        let size = filter.contentRect.size
        guard size.width > 0, size.height > 0 else { return nil }
        let scale = min(CGFloat(filter.pointPixelScale), 1800 / max(size.width, size.height))
        let config = SCStreamConfiguration()
        config.width = max(1, Int(size.width * scale))
        config.height = max(1, Int(size.height * scale))
        config.showsCursor = true
        guard let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config),
              selection == id, VoicePictures.allowed, !Task.isCancelled else { return nil }
        guard let picture = await VoicePictures.writeDesktop(image) else { return nil }
        guard selection == id, VoicePictures.allowed, !Task.isCancelled else {
            VoicePictures.remove([picture])
            return nil
        }
        return picture
    }

    enum Request { case other, inspect, stopSharing, unsupported }

    /// A source name routes a command, but never authorizes a picture by itself.
    /// Only accept an inspection request at the start, not words being dictated.
    nonisolated static func route(_ phrase: String) -> Request {
        let words = phrase.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"^(?:(?:cascade|codex|hey cascade|hey codex|please)[,， ]+)+"#, with: "", options: .regularExpression)
        let prefix = #"^(?:(?:desktop|screen)(?=[\s,.:，。：—-]|$)|桌面|屏幕|螢幕)[\s,.:，。：—-]*"#
        let source = words.range(of: prefix, options: .regularExpression)
        let body = String(words[(source?.upperBound ?? words.startIndex)...])
            .replacingOccurrences(of: #"^(?:(?:can|could|would|will) you |please[, ]+|请|請|帮我|幫我|可以|能不能|能否|麻烦|麻煩)+"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: " .。!！?？"))
        func matches(_ pattern: String) -> Bool { body.range(of: pattern, options: .regularExpression) != nil }

        if matches(#"^(?:stop|end|disable|turn off|cancel) (?:sharing(?: (?:my |the |this )?(?:screen|desktop|window|display))?|(?:my |the )?(?:screen|desktop|window|display) sharing)(?:,? please)?$"#)
            || matches(#"^(?:停止|关闭|關閉|取消|结束|結束)(?:(?:共享|分享)(?:我的)?(?:屏幕|桌面|螢幕|窗口|視窗)?|(?:屏幕|桌面|螢幕|窗口|視窗)(?:共享|分享))(?:吗|嗎)?$"#) {
            return .stopSharing
        }

        // A reference to the screen in quoted text or in a question about sharing
        // is not a request to inspect it. Match a visual object or location.
        let fallback: Request = source == nil ? .other : .unsupported
        guard !matches(#"["“”‘「」『』]|(?:^|\s)'[^']+'|\b(?:screen|desktop|window) sharing\b"#) else { return fallback }
        let display = #"(?:my screen|my desktop|this screen|the screen|(?:the |my |this )?shared window)"#
        let inspect = #"(?:look at|read|describe|summarize|inspect|see|explain)"#
        if matches("^\(inspect) \(display)$") ||
            matches(#"^(?:what|where|why|how many|how much|is|are|do|does|look at|read|describe|summarize|inspect|explain|see)\b.*\b(?:on|in) (?:\#(display)|screen)(?: (?:right )?now)?$"#) ||
            matches(#"^(?:看看|看一下|看下|描述|总结|總結|读一下|讀一下|解释|解釋)(?:我的屏幕|我的桌面|共享窗口|我的螢幕|共享視窗)(?:的内容|的內容)?$"#) ||
            matches(#"^(?:看看|看一下|看下)?(?:我的屏幕|我的桌面|共享窗口|我的螢幕|共享視窗)(?:上|里|裡)?(?:有什么|有什麼|显示什么|顯示什麼)$"#) {
            return .inspect
        }
        guard source != nil else { return .other }
        let visible = #"(?:chart|graph|diagram|image|picture|table|text|window|page|message|error|warning|dialog|button|code|document|file|app|icon|label|panel|menu|form|screenshot|interface|layout)"#
        if matches(#"^\#(inspect) (?:(?:this|that|these|those|the|my) \#(visible)s?|what(?:['’]s| is) (?:here|visible|shown|showing))$"#) ||
            matches(#"^(?:what|where|why|how|is|are|does|do|which)\b.*\b(?:visible|shown|showing|(?:this|that|these|those) (?:right )?\#(visible)s?)\b"#) ||
            matches(#"^what(?:['’]s| is) (?:this|that|on screen|(?:wrong |happening )?here)$"#) ||
            matches(#"^(?:上面?)?(?:有什么|有什麼|显示什么|顯示什麼|这是什么|這是什麼)$"#) ||
            matches(#"^(?:看看|看一下|看下|读一下|讀一下|總結|总结|解释|解釋|描述)(?:一下)?(?:这个|這個|这张|這張|当前|當前|上面)(?:图表?|圖表?|错误|錯誤|窗口|視窗|页面|頁面|按钮|按鈕|代码|程式碼|内容|內容|文字|提示|画面|畫面)$"#) {
            return .inspect
        }
        return .unsupported
    }
}
