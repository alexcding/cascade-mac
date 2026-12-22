import SwiftUI

/// Hosts the Pull Requests page. It has no pushed pages, so this is its root and nothing more.
struct PullRequestsCoordinatorView: View {
    @Bindable var coordinator: PullRequestsCoordinator

    var body: some View {
        if case .pullRequests(let model) = coordinator.root {
            PullRequestsView(model: model)
        }
    }
}
