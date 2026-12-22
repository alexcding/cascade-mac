import SwiftUI

/// The Pull Requests page's body: its tabs, the Dashboard's own (`PillTabs`) at the Dashboard's
/// margins, over the model's web view, which draws the list and the open pull request.
struct PullRequestsView: View {
    let model: PullRequestsViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PillTabs(values: PullRequestsFilter.allCases, selection: model.filter, title: \.title,
                     count: { model.counts[$0] }, id: "pull-requests-tabs") { model.select($0) }
                // The page's first row starts 7pt down (`styles.css`): 20 in all, as the Dashboard's.
                .padding(.horizontal, 28).padding(.top, 12).padding(.bottom, 13)
            DevicePageSurface(webView: model.webView)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay {
                    // The page draws its own errors; only one that never came up needs saying here.
                    if !model.ready, let failure = model.failure {
                        ContentUnavailableView("Pull Requests", systemImage: "exclamationmark.triangle", description: Text(failure))
                    }
                }
                .accessibilityIdentifier("pull-requests")
        }
            .onAppear { model.shown = true }
            .onDisappear { model.shown = false }
    }
}
