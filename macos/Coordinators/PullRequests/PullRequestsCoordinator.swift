import Foundation
import Observation

@MainActor protocol PullRequestsFeatureFactory {
    func pullRequests() -> PullRequestsViewModel
}

@MainActor struct NativePullRequestsFeatureFactory: PullRequestsFeatureFactory {
    /// What makes the app's web pages: the Changes tab shows GitHub's.
    var pages = BrowserPageFactory()
    func pullRequests() -> PullRequestsViewModel { PullRequestsViewModel(pages: pages, preferences: .standard) }
}

/// What the page asks of the app.
@MainActor protocol PullRequestsCoordinating: AnyObject {
    func performPullRequestsAction(_ action: PullRequestsViewModel.Action)
}

@MainActor @Observable final class PullRequestsCoordinator: Coordinatable {
    var root: Destination = .none
    @ObservationIgnored var action: ((Action) -> Void)?

    let model: PullRequestsViewModel
    private(set) var retired = false
    @ObservationIgnored var isOwned: () -> Bool = { true }
    @ObservationIgnored var canPresent: () -> Bool = { true }
    @ObservationIgnored weak var runtime: (any PullRequestsCoordinating)?

    init(model: PullRequestsViewModel) {
        self.model = model
        root = .pullRequests(model)
        model.onAction = { [weak self] in self?.handle($0) }
    }
    func handle(_ action: Action) { self.action?(action) }
    func handle(_ action: PullRequestsViewModel.Action) {
        guard !retired, isOwned(), canPresent() else { return }
        runtime?.performPullRequestsAction(action)
    }
    func retire() { retired = true; isOwned = { false }; canPresent = { false }; runtime = nil; model.retire() }
}

extension AppCoordinator {
    @discardableResult func installPullRequests(_ model: PullRequestsViewModel, runtime: (any PullRequestsCoordinating)? = nil) -> PullRequestsCoordinator {
        if let existing = pullRequestsCoordinator, existing.model === model { return existing }
        pullRequestsCoordinator?.retire()
        let child = PullRequestsCoordinator(model: model)
        child.runtime = runtime
        child.isOwned = { [weak self, weak model] in
            guard let self, let model else { return false }
            return pullRequestsCoordinator?.model === model
        }
        child.canPresent = { [weak self] in
            self?.selection == .pullRequests && self?.canPresent == true && self?.canOpenExternalRoute() == true
        }
        pullRequestsCoordinator = child
        refreshRoot()
        return child
    }

    @discardableResult func makePullRequests(factory: any PullRequestsFeatureFactory, runtime: any PullRequestsCoordinating) -> PullRequestsViewModel {
        installPullRequests(factory.pullRequests(), runtime: runtime).model
    }
}
