import Foundation
import Observation

/// This Mac's side of being reached from other networks (docs/remote/08-anywhere.md): while remote access
/// is on, it looks for paired devices' offers in iCloud, has the backend open a way in for each
/// (`RemoteServing.tunnel`), and leaves the answer. The backend decides whose offers are good.
///
/// A push says when an offer is left. It takes some seconds, and iCloud may hold one back, so this also looks
/// by itself: every few seconds while a phone looks at this Mac or did a moment ago, which is when one changes
/// networks or is opened again, and else often enough that a device still waits for the answer
/// (`TunnelService.patience`).
@MainActor @Observable final class RemoteMeeting {
    /// Why devices cannot find this Mac through iCloud now, or nil when they can.
    private(set) var problem: String?
    /// Whether this build is signed to make invitation links (`RemoteCloud.invites`).
    let canInvite: Bool

    @ObservationIgnored private let store: any RendezvousStoring
    @ObservationIgnored private let news: (any NewsCarrying)?
    @ObservationIgnored private let interval: Duration
    @ObservationIgnored private let closely: Duration
    /// Until when a phone is likely to ask.
    @ObservationIgnored private var expecting = Date.distantPast
    @ObservationIgnored private var running: (host: String, task: Task<Void, Never>)?
    @ObservationIgnored private var service: (any RemoteServing)?
    @ObservationIgnored private var waiting: Task<Void, Never>?
    /// Told to look while a look was under way: it looks once more.
    @ObservationIgnored private var again = false
    @ObservationIgnored private var prepared = false
    /// Held while it runs: macOS slows the timers of an app in the background (App Nap), and a device would
    /// give up before the next look. The Mac still sleeps as it would.
    @ObservationIgnored private var awake: (any NSObjectProtocol)?

    init(store: any RendezvousStoring, news: (any NewsCarrying)? = nil, canInvite: Bool = true, interval: Duration = .seconds(10), closely: Duration = .seconds(3)) {
        self.store = store
        self.news = news
        self.canInvite = canInvite
        self.interval = interval
        self.closely = closely
    }

    /// The Mac known by `host` (its certificate's fingerprint) can be met, through `service`.
    func start(host: String, service: any RemoteServing) {
        self.service = service
        guard running?.host != host else { return }
        stop()
        self.service = service
        awake = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Devices may connect from anywhere")
        running = (host, Task { [weak self] in await self?.run(host) })
    }

    func stop() {
        running?.task.cancel(); running = nil
        if let awake { ProcessInfo.processInfo.endActivity(awake) }
        awake = nil
        waiting?.cancel(); waiting = nil
        service = nil; problem = nil; again = false; prepared = false
    }

    /// A push came: an offer may be waiting.
    func look() {
        again = true
        waiting?.cancel()
    }

    /// A phone looks at this Mac, or the last one stopped.
    func near(_ looking: Bool) {
        expecting = looking ? .distantFuture : .now + 180
        look()
    }

    /// The paired devices or the invitations changed: a place no longer anyone's goes.
    func changed() {
        prepared = false
        look()
    }

    /// Makes a link that lets one person with another Apple Account ask to connect to this Mac.
    func invite(name: String, address: String) async throws -> (id: String, link: URL) {
        guard canInvite else { throw RendezvousError(message: String(localized: "This version of Cascade can’t make invitation links.")) }
        guard let service, let host = running?.host else { throw RendezvousError(message: String(localized: "Turn on Connect from anywhere first.")) }
        let made = try await service.makeInvitation()
        do {
            return (made.id, try await store.invite(RemoteInvitation(id: made.id, host: host, name: name, address: address, token: made.token, expires: made.expires)))
        } catch {
            try? await service.cancel(invitation: made.id)
            throw error
        }
    }

    /// Tells the devices met at the places of `clients` that an agent of `task` finished, or asks. One that
    /// iCloud does not take is not told later: it would no longer be news.
    func tell(task: String, asks: Bool, clients: [String]) async {
        guard let news, let host = running?.host else { return }
        do { try await news.tell(RemoteNews(task: task, asks: asks), clients: clients, host: host) } catch {
            RemoteBonjour.log.error("notification not sent: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Who took up an invitation, when iCloud tells it.
    func guest(_ id: String) async -> String? {
        guard let host = running?.host else { return nil }
        return await store.guest(id, host: host)
    }

    private func run(_ host: String) async {
        while !Task.isCancelled {
            again = false
            do {
                if !prepared {
                    // Set first: a change told meanwhile has it done again.
                    prepared = true
                    let places = try await store.prepare(host: host)
                    if !places.isEmpty, let service {
                        // Read after the places were: an invitation is stored before its place is made,
                        // so a new one's is never taken for a leftover.
                        // Clients last: one let in meanwhile has left the first list for the second.
                        let invited = try await service.invitations().map(\.id)
                        let known = try await Set(invited).union(service.clients().map { $0.place ?? $0.id })
                        for id in places.subtracting(known) { try await store.remove(guest: id, host: host) }
                    }
                }
                let offers = try await store.offers(host: host)
                guard !Task.isCancelled else { return }
                problem = nil
                // Apart, so one that takes its time holds up no other.
                // One that gets no way in soon asks again.
                if !offers.isEmpty { expecting = max(expecting, .now + 60) }
                if let service { for offer in offers { Task { await self.answer(offer, service) } } }
            } catch {
                guard !Task.isCancelled else { return }
                problem = error.localizedDescription
                // The place itself may be gone, removed with the app's iCloud data.
                prepared = false
                RemoteBonjour.log.error("iCloud offers: \(error.localizedDescription, privacy: .public)")
            }
            if again { continue }
            let wait = Task { [interval = expecting > .now ? min(closely, interval) : interval] in _ = try? await Task.sleep(for: interval) }
            waiting = wait
            await wait.value
        }
    }

    private func answer(_ left: LeftOffer, _ service: any RemoteServing) async {
        do {
            let answer = try await service.tunnel(left.offer)
            try await store.reply(answer, to: left)
            RemoteBonjour.log.notice("answered a device through iCloud")
        } catch {
            RemoteBonjour.log.error("offer not answered: \(error.localizedDescription, privacy: .public)")
        }
    }
}
