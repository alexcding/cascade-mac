import Foundation
import Observation

@MainActor @Observable public final class NotificationStore {
    enum Action: Equatable {
        case enable, previewSound(String), openDelivered(NativeNotice)
    }
    @ObservationIgnored var onAction: (Action) -> Void = { _ in }
    private(set) var retired = false
    private(set) var actionError: String?
    private(set) var permission: NotificationPermission = .unavailable
    private(set) var error: String?
    private(set) var requesting = false
    private(set) var recent: [NativeNotice] = []
    /// Whether the main window is in front, key, where Activity needs no banner: the person is
    /// already in the app, and Settings → Activity keeps the line.
    @ObservationIgnored public var isMainWindowInFront: () -> Bool = { false }
    /// The main window is in front showing this session: its agent's notice would tell what is on screen.
    @ObservationIgnored var isShowingSession: (String) -> Bool = { _ in false }
    @ObservationIgnored private var delivery: (any NotificationDelivery)?
    @ObservationIgnored private var reviewTracker = ReviewAnnouncementTracker()
    @ObservationIgnored private var activityKeys: [Data] = []
    @ObservationIgnored private var tasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var authorizationRead: UUID?

    func configure(_ delivery: any NotificationDelivery) {
        guard !retired else { return }
        _ = cancelOperations()
        self.delivery = delivery
        error = nil
        refreshAuthorization()
    }

    func accepts(_ delivery: any NotificationDelivery) -> Bool { !retired && self.delivery === delivery }
    private func isCurrent(_ generation: UUID) -> Bool { !retired && self.generation == generation && !Task.isCancelled }

    public func refreshAuthorization() {
        guard !retired, authorizationRead == nil, !requesting, let delivery else { return }
        let revision = UUID(); authorizationRead = revision
        let generation = generation
        enqueue { [weak self] in
            guard let self, isCurrent(generation) else { return }
            let access = await delivery.access()
            guard isCurrent(generation), authorizationRead == revision else { return }
            permission = access.permission; authorizationRead = nil
        }
    }

    var canEnable: Bool { !retired && delivery != nil && authorizationRead == nil && !requesting && permission == .notDetermined }
    func enable() { if canEnable { onAction(.enable) } }
    func previewSound(_ sound: String) { if !retired, sound != "off" { onAction(.previewSound(sound)) } }

    func requestAuthorization() {
        guard canEnable, let delivery else { return }
        requesting = true; authorizationRead = nil
        let generation = generation
        enqueue { [weak self] in
            guard let self, isCurrent(generation) else { return }
            defer { if self.generation == generation { requesting = false } }
            do {
                try await delivery.requestAuthorization()
                guard isCurrent(generation) else { return }
                let access = await delivery.access()
                guard isCurrent(generation) else { return }
                permission = access.permission; error = nil
            } catch { if isCurrent(generation) { self.error = error.localizedDescription } }
        }
    }

    func playPreview(_ sound: String) {
        guard !retired, sound != "off", let delivery else { return }
        do { try delivery.playReviewSound(sound); error = nil }
        catch { self.error = error.localizedDescription }
    }

    /// Review requests are consumed when turned off too, so turning them on again tells only new ones.
    func receiveReviews(_ prs: [TrayPR], sound: String, enabled: Bool = true) {
        guard !retired else { return }
        let fresh = reviewTracker.consume(prs)
        guard enabled, !fresh.isEmpty else { return }
        let notices = fresh.map {
            NativeNotice(kind: .review, title: String(localized: "Review requested"), body: String(localized: "PR #\($0.number) \($0.title)"),
                         url: $0.webURL?.absoluteString, repo: $0.repo, number: $0.number)
        }
        deliver(notices, reviewSound: sound)
    }

    func receiveActivity(_ event: ActivityEvent, enabled: Bool) {
        guard !retired else { return }
        // The server has no replay IDs. Deduplicate recent identical timestamped
        // events, bounded independently of the visible recent activity list.
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        if event.created_at != nil, let key = try? encoder.encode(event) {
            if activityKeys.contains(key) { return }
            activityKeys.append(key)
            if activityKeys.count > 256 { activityKeys.removeFirst(activityKeys.count - 256) }
        }
        let notice = event.message
        recent.insert(notice, at: 0)
        if recent.count > 20 { recent.removeLast(recent.count - 20) }
        // A quiet line is history, one of several caught up on at once: the line that counts
        // them is the notice.
        guard enabled, event.payload?.quiet != true, !isMainWindowInFront() else { return }
        deliver([notice])
    }

    /// An agent finished or asks, in a session not on screen.
    func receiveAgent(_ notice: NativeNotice) {
        guard !retired, let task = notice.task, !isShowingSession(task) else { return }
        deliver([notice])
    }

    private func deliver(_ notices: [NativeNotice], reviewSound: String? = nil) {
        guard !retired, let delivery else { return }
        let generation = generation
        enqueue { [weak self] in
            guard let self, isCurrent(generation) else { return }
            let access = await delivery.access()
            guard isCurrent(generation) else { return }
            guard access.permission == .authorized else { return }
            var delivered = false
            for notice in notices {
                do {
                    try Task.checkCancellation()
                    try await delivery.deliver(notice)
                    guard isCurrent(generation) else { return }
                    delivered = true
                    error = nil
                } catch { if isCurrent(generation) { self.error = error.localizedDescription } }
            }
            if isCurrent(generation), delivered, access.soundAllowed, let reviewSound, reviewSound != "off" {
                do { try delivery.playReviewSound(reviewSound) }
                catch { self.error = String(localized: "Could not play review sound: \(error.localizedDescription)") }
            }
        }
    }

    // Rechecked when the system asks, since the window may have come to the front since.
    func shouldPresentBanner(for notice: NativeNotice) -> Bool {
        guard !retired else { return false }
        switch notice.kind {
        case .activity: return !isMainWindowInFront()
        case .agent: return !(notice.task.map(isShowingSession) ?? false)
        case .review: return true
        }
    }

    func openDelivered(_ notice: NativeNotice) { if !retired { onAction(.openDelivered(notice)) } }
    func didOpen(_ notice: NativeNotice, success: Bool) {
        guard !retired else { return }
        actionError = success ? nil : String(localized: "Could not open the notification link.")
    }

    private func enqueue(_ action: @escaping @MainActor () async -> Void) {
        let id = UUID()
        tasks[id] = Task { [weak self] in
            await action()
            self?.tasks.removeValue(forKey: id)
        }
    }

    func waitForDelivery() async {
        for task in Array(tasks.values) { await task.value }
    }

    private func cancelOperations() -> [Task<Void, Never>] {
        generation = UUID(); authorizationRead = nil; requesting = false
        let pending = Array(tasks.values); tasks.removeAll()
        pending.forEach { $0.cancel() }
        return pending
    }

    func retire() {
        retired = true; onAction = { _ in }; isMainWindowInFront = { false }; isShowingSession = { _ in false }
        _ = cancelOperations(); delivery = nil
    }

    func stop() async {
        let pending = cancelOperations()
        for task in pending { await task.value }
        // New work may start while old tasks drain; never clear its bookkeeping.
        // Keep review markers across backend reconnects to avoid repeat alerts.
    }
}
