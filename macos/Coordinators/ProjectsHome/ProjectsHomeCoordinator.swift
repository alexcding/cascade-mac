import Foundation
import Observation

@MainActor protocol ProjectsHomeFeatureFactory {
    func dashboard(pageActions: any PageActionServing) -> ProjectsHomeViewModel
}

@MainActor struct NativeProjectsHomeFeatureFactory: ProjectsHomeFeatureFactory {
    func dashboard(pageActions: any PageActionServing) -> ProjectsHomeViewModel { ProjectsHomeViewModel(pageActions: pageActions) }
}

@MainActor @Observable final class ProjectsHomeCoordinator: Coordinatable {
    var root: Destination = .none
    @ObservationIgnored var action: ((Action) -> Void)?

    let model: ProjectsHomeViewModel
    let shell: ShellStore
    private(set) var retired = false
    @ObservationIgnored var isOwned: () -> Bool = { true }
    @ObservationIgnored var canPresent: () -> Bool = { true }
    /// The toolbar's New Project, handed to the app, and whether the app can make one now.
    @ObservationIgnored var requestNewProject: () -> Void = {}
    /// A project's page, from its name on Projects, handed to the app.
    @ObservationIgnored var requestProject: (String) -> Void = { _ in }
    @ObservationIgnored var requestSession: (String) -> Void = { _ in }
    @ObservationIgnored var requestChat: (String) -> Void = { _ in }
    /// The Pull Requests page, from an Overview total.
    @ObservationIgnored var requestPullRequests: (PullRequestsFilter, String?) -> Void = { _, _ in }
    @ObservationIgnored var canCreateProject: () -> Bool = { false }

    init(model: ProjectsHomeViewModel, shell: ShellStore = ShellStore()) {
        self.model = model
        self.shell = shell
        root = .dashboard(model, shell)
        model.onAction = { [weak self] in self?.handle($0) }
    }
    func handle(_ action: Action) {
        if case .dashboard(let action) = action { handle(action) } else { self.action?(action) }
    }
    func handle(_ action: ProjectsHomeViewModel.Action) {
        guard !retired, isOwned(), canPresent() else { return }
        switch action {
        // Only after the gate above, so a hidden or blocked dashboard stays silent rather than warn.
        case .open(let request):
            if model.prs.connected { model.navigation.open(request) } else { model.navigation.reject("Connect to open pull requests in Cascade.") }
        case .openProject(let id): requestProject(id)
        case .openSession(let id): requestSession(id)
        case .openChat(let id): requestChat(id)
        case .showPullRequests(let filter, let project): requestPullRequests(filter, project)
        case .board(.open(let request)):
            guard model.tab == .board else { return }
            model.board?.navigation.open(request)
        }
    }
    /// New Project, from the page's toolbar, while the page is the one on screen.
    func newProject() {
        guard !retired, isOwned(), canPresent(), canCreateProject() else { return }
        requestNewProject()
    }
    func retire() {
        retired = true; isOwned = { false }; canPresent = { false }; requestNewProject = {}; canCreateProject = { false }
        requestProject = { _ in }; requestSession = { _ in }
        requestChat = { _ in }; requestPullRequests = { _, _ in }
        model.retire()
    }
}

extension AppCoordinator {
    @discardableResult func installProjectsHome(_ model: ProjectsHomeViewModel, shell: ShellStore = ShellStore()) -> ProjectsHomeCoordinator {
        if let existing = projectsHomeCoordinator, existing.model === model { return existing }
        projectsHomeCoordinator?.retire()
        let child = ProjectsHomeCoordinator(model: model, shell: shell)
        child.isOwned = { [weak self, weak model] in
            guard let self, let model else { return false }
            return projectsHomeCoordinator?.model === model
        }
        child.canPresent = { [weak self] in
            self?.selection == .overview && self?.canPresent == true && self?.canOpenExternalRoute() == true
        }
        child.requestNewProject = { [weak self] in self?.rootRuntime?.performRootCommand(.newProject) }
        child.canCreateProject = { [weak self] in self?.rootRuntime?.canPerform(.newProject) ?? false }
        child.requestProject = { [weak self] id in self?.rootRuntime?.openProjectSettings(id) }
        child.requestSession = { [weak self] id in self?.rootRuntime?.openSession(id) }
        child.requestChat = { [weak self] id in self?.navigate(to: .chat(id)) }
        child.requestPullRequests = { [weak self] filter, project in
            self?.navigate(to: .pullRequests)
            self?.pullRequestsCoordinator?.model.show(filter, project: project)
        }
        projectsHomeCoordinator = child
        model.onScreen = selection == .overview
        model.appearance = appearance
        refreshRoot()
        return child
    }

    func makeProjectsHome(factory: any ProjectsHomeFeatureFactory, pageActions: any PageActionServing, shell: ShellStore = ShellStore()) -> ProjectsHomeViewModel {
        installProjectsHome(factory.dashboard(pageActions: pageActions), shell: shell).model
    }
}
