import Foundation

/// What the Pull Requests page asks of the app.
extension AppViewModel: PullRequestsCoordinating {
    func performPullRequestsAction(_ action: PullRequestsViewModel.Action) {
        switch action {
        case .openLink(let url): desktop.openBrowser(url)
        case .copy(let text): copy(text)
        case .agent(let request): askAgent(request)
        }
    }

    /// The pull request's session when it has one, told the prompt if there is one; else New Task on
    /// the pull request, holding the prompt, which names it. No session is made here.
    private func askAgent(_ request: PullRequestAgentRequest) {
        let page = OpenPageRequest(url: request.url, kind: "github", title: request.title, projectID: request.projectID)
        if let prompt = request.prompt {
            if let session = existingSession(for: page) {
                // Said here, on the page, which a session's screen would not: it shows no errors.
                guard session.agent.driver != nil else {
                    reportRootError(String(localized: "The pull request's session runs no agent to ask."))
                    return
                }
                // Typed at a prompt the agent has up, its Return would answer it.
                if let terminal = terminals["task:\(session.id)"], terminal.isLive, terminal.agentTurns.mayBeAsking {
                    reportRootError(String(localized: "The agent of the pull request's session may be waiting for your answer. Answer it there, then ask again."))
                    return
                }
                // As a scheduled run's prompt goes: typed to the agent at work there, or what the
                // session's agent starts with. The session is shown once it is on its way.
                automationLaunch(AutomationLaunch(taskID: session.id, prompt: prompt, fresh: false,
                                                  automation: request.title, automationID: "", key: ""), origin: .interactive)
            } else if canStartSession {
                openStart(in: request.projectID, text: prompt)
            } else {
                reportRootError(String(localized: "A session cannot be started right now."))
            }
            return
        }
        Task {
            do { try await openPage(page) } catch { reportRootError(error.localizedDescription) }
        }
    }
}
