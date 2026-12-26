import SwiftUI

/// The Pull Requests page's body: the model's web view, which draws the list and, beside it, the open
/// pull request. The page's tabs, the Dashboard's own (`PillTabs`) at the Dashboard's margins, stand over
/// the list's column, whose room for them is the page's to leave (`styles.css`), and go when it does.
struct PullRequestsView: View {
    let model: PullRequestsViewModel

    var body: some View {
        PullRequestsSurface(page: model.webView, pull: model.open, gap: model.gap)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay {
                // The page draws its own errors; only one that never came up needs saying here.
                if !model.ready, let failure = model.failure {
                    ContentUnavailableView("Pull Requests", systemImage: "exclamationmark.triangle", description: Text(failure))
                }
            }
            .accessibilityIdentifier("pull-requests")
            .overlay(alignment: .topLeading) {
                if model.listWidth != 0 {
                    PillTabs(values: PullRequestsFilter.allCases, selection: model.filter, title: \.title,
                             count: { model.counts[$0] }, id: "pull-requests-tabs") { model.select($0) }
                        .padding(.leading, 28).padding(.trailing, 8).padding(.top, 12)
                        .frame(width: model.listWidth)
                }
            }
            .onAppear { model.shown = true }
            .onDisappear { model.shown = false }
    }
}
