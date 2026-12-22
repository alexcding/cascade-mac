import SwiftUI

/// The Pull Requests page's body: the model's web view, which draws the list and, beside it, the open
/// pull request. The page's tabs, the Dashboard's own (`PillTabs`) at the Dashboard's margins, stand over
/// the list's column, whose room for them is the page's to leave (`styles.css`), and go when it does.
struct PullRequestsView: View {
    let model: PullRequestsViewModel

    var body: some View {
        PullRequestsSurface(page: model.webView, gitHub: model.gitHub?.webView, kept: model.gitHubViews, gap: model.gap)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay {
                // The page draws its own errors; only one that never came up needs saying here.
                if !model.ready, let failure = model.failure {
                    ContentUnavailableView("Pull Requests", systemImage: "exclamationmark.triangle", description: Text(failure))
                }
            }
            .overlay(alignment: .topLeading) {
                if let gap = model.gap, !gap.covered, let page = model.gitHub {
                    gitHubState(page)
                        .frame(width: gap.frame.width, height: gap.frame.height)
                        .offset(x: gap.frame.minX, y: gap.frame.minY)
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

    /// GitHub's page before it has drawn anything, or when it could not be loaded.
    @ViewBuilder private func gitHubState(_ page: BrowserPage) -> some View {
        if let error = page.error {
            ContentUnavailableView {
                Label("Pull Requests", systemImage: "exclamationmark.triangle")
            } description: { Text(error) } actions: { Button("Reload Page") { page.reload() } }
        } else if page.title.isEmpty {
            ProgressView().controlSize(.small)
        }
    }
}
