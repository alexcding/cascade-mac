import SwiftUI

/// The Pull Requests page's body: the model's own web view, attached.
struct PullRequestsView: View {
    let model: PullRequestsViewModel

    var body: some View {
        DevicePageSurface(webView: model.webView)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay {
                // The page draws its own errors; only one that never came up needs saying here.
                if !model.ready, let failure = model.failure {
                    ContentUnavailableView("Pull Requests", systemImage: "exclamationmark.triangle", description: Text(failure))
                }
            }
            .accessibilityIdentifier("pull-requests")
            .onAppear { model.shown = true }
            .onDisappear { model.shown = false }
    }
}
