import AppKit

extension AppViewModel: NotificationCoordinating {
    func acknowledgeNotificationReview(repo: String, number: Int) {
        shell.acknowledgeReview(repo: repo, number: number)
    }
    /// A notice opens as a row's click does (`openPage`): its page's session or its project's
    /// Start, in Cascade, so the caller brings the window up. A page no project claims is reported
    /// where the app reports errors, and the caller brings the window up for that too. A
    /// superseded click opens nothing.
    func openNotificationPage(_ request: OpenPageRequest) async throws -> Bool {
        // The notice's coordinator brings the window up for a failure itself.
        do { try await openPage(request) } catch { reportOutsideOpenFailure(error, showWindow: false); throw error }
        return true
    }

    func openNotificationSession(_ task: String) -> Bool {
        guard coordinator.canPresent else { return false }
        guard sessions.contains(where: { $0.id == task }) else {
            // A click that launched the app comes before the sessions are listed: kept until they are.
            guard lastUpdate == nil else { return false }
            pendingNotificationSession = task
            return true
        }
        showSession(task)
        return true
    }
    /// After each sessions read: the session a notice was clicked for while they were not listed yet.
    func showPendingNotificationSession() {
        guard let task = pendingNotificationSession, lastUpdate != nil else { return }
        pendingNotificationSession = nil
        if sessions.contains(where: { $0.id == task }) { showSession(task) }
    }

    public func configureNativeNotifications(isMainWindowInFront: @escaping () -> Bool,
                                            showWindow: @escaping () -> Void) {
        shell.notifications.isMainWindowInFront = isMainWindowInFront
        shell.notifications.isShowingSession = { [weak self] id in
            guard let self, isMainWindowInFront(), case .session(id) = selection else { return false }
            return true
        }
        followNotifyKinds()
        coordinator.notificationCoordinator?.showWindow = showWindow
        self.showMainWindow = showWindow
        shell.notifications.configure(MacNotificationDelivery(store: shell.notifications))
    }
}

// MARK: - Agents' notices and the Dock badge

extension AppViewModel {
    /// How long an agent's news must stand to be told: a question answered at once, or a turn seen as it ends, is not.
    static let agentNewsSettle: Duration = .seconds(2)

    /// Each sidebar load: the Dock badge counts the sessions waiting on someone, and a session whose agent just finished
    /// unseen or asks is told, once, if it still does a moment later.
    func noteAgentNews() {
        refreshDockBadge()
        let kinds = shell.notifyKinds
        for (id, news) in agentNews.consume(sidebarStates) where news == .asks ? kinds.agentAsks : kinds.agentDone {
            let token = UUID()
            agentNewsSettling[id] = token
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: Self.agentNewsSettle)
                guard let self, agentNewsSettling[id] == token else { return }
                agentNewsSettling[id] = nil
                guard let state = sidebarStates[id], AgentNewsTracker.news(state) == news else { return }
                let kinds = shell.notifyKinds
                guard news == .asks ? kinds.agentAsks : kinds.agentDone, let notice = agentNotice(id, news) else { return }
                shell.notifications.receiveAgent(notice)
            }
        }
    }

    func agentNotice(_ id: String, _ news: AgentNewsTracker.News) -> NativeNotice? {
        guard let session = sessions.first(where: { $0.id == id }) else { return nil }
        let turns = terminals["task:\(id)"]?.agentTurns
        let agent = AgentDrivers.of(turns?.cli ?? session.cli)?.name ?? String(localized: "The agent")
        let title = session.title.isEmpty ? session.branch : session.title
        let body: String
        switch news {
        case .asks:
            let asked = (turns?.asked ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            body = asked.isEmpty ? String(localized: "\(agent) needs your input") : String(asked.prefix(200))
        case .finished:
            body = String(localized: "\(agent) finished")
        }
        return NativeNotice(kind: .agent, title: title, body: body, task: id)
    }

    func refreshDockBadge() {
        let count = shell.notifyKinds.dockBadge ? AgentNewsTracker.waiting(sidebarStates) : 0
        guard count != dockBadge else { return }
        dockBadge = count
        NSApp?.dockTile.badgeLabel = count > 0 ? String(count) : nil
    }

    /// Follows the kinds as they are switched: the badge at once, and the backend told the agents' two.
    func followNotifyKinds() {
        notifyKindsWatch = Observing(changed: { [weak self] in self?.shell.notifyKinds }) { [weak self] _ in
            self?.refreshDockBadge()
            self?.tellNotifyConfig()
        }
    }

    func connectNotifyConfig(_ service: any SettingsService) {
        notifyConfig = service
        toldNotifyConfig = nil
        tellNotifyConfig()
    }

    /// One that fails is told again with the next change or connection.
    func tellNotifyConfig() {
        guard let service = notifyConfig else { return }
        let config = shell.notifyKinds.config
        guard config != toldNotifyConfig else { return }
        toldNotifyConfig = config
        Task { [weak self] in
            do { try await service.save(config) } catch {
                guard let self, toldNotifyConfig == config else { return }
                toldNotifyConfig = nil
            }
        }
    }
}
