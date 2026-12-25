import AppKit
import SwiftUI
import WebKit

/// Where the Simulator tab shows its page: attaches the model's web view, never makes one.
@MainActor struct DevicePageSurface: NSViewRepresentable {
    /// The model's page, read by the view's body so that the page made on first show is attached.
    let webView: WKWebView?

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        attach(to: container)
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {
        attach(to: container)
    }

    private func attach(to container: NSView) {
        guard let webView, webView.superview !== container else { return }
        webView.removeFromSuperview()
        webView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(webView)
        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            webView.topAnchor.constraint(equalTo: container.topAnchor),
            webView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
    }
}

/// The Simulator tab's body.
struct DevicePageView: View {
    let model: DevicePageModel

    var body: some View {
        DevicePageSurface(webView: model.webView)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // Under the pane's bar, not behind it: a background into the top safe area hides its tabs.
            .background(Theme.paneBackground, ignoresSafeAreaEdges: [])
            .accessibilityIdentifier("workspace-simulator-panel")
            .onAppear { model.shown = true }
            .onDisappear { model.shown = false }
    }
}
