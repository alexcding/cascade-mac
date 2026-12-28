import AppKit
import WebKit

/// The Simulator tab's body: attaches the model's web view, never makes one.
final class DevicePageView: PaintedView {
    private let model: DevicePageModel
    private weak var attached: WKWebView?

    init(model: DevicePageModel) {
        self.model = model
        super.init(.windowBackgroundColor)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityIdentifier("workspace-simulator-panel")
    }

    /// AppKit watches what this reads: the page is made on first show, and attached then.
    override func layout() {
        super.layout()
        guard let web = model.webView, web !== attached else { return }
        attached = web
        web.translatesAutoresizingMaskIntoConstraints = true
        web.fill(self)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Not from inside the update that put it here, and only as it stands once that is done.
        DispatchQueue.main.async { [self] in
            if window != nil { model.shown = true }
            // Taken by another view of the same page, which shows it.
            else if attached == nil || attached?.superview == nil || attached?.superview === self { model.shown = false }
        }
    }
}
