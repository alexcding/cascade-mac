import Foundation
import OSLog

/// Reaches a paired Mac from another network: leaves an offer in iCloud, waits for the Mac's answer and
/// has the transport connect to it. Every request to that Mac then goes through the tunnel while it lives.
protocol Tunnelling: Sendable {
    func open(to mac: PairedMac) async throws
    /// Asks the Mac that sent an invitation to let this device in, and answers it as paired.
    /// `replaces` is the token held for that Mac before.
    func redeem(_ invite: RemoteInvite, label: String, replaces: String?) async throws -> PairedMac
}

struct TunnelService: Tunnelling {
    let remote: any RemoteServing
    let place: any RendezvousStoring
    /// A push wakes the Mac within a few seconds. One held back by iCloud leaves it to look by itself,
    /// which it does more often than this (`RemoteMeeting`).
    var patience: Duration = .seconds(45)
    var pause: Duration = .seconds(1)
    /// Each step, as the Mac logs its own: with no addresses in it.
    private static let log = Logger(subsystem: "com.alexcding.cascades", category: "remote")

    /// The iCloud container this build is signed for, or nil in one that is not (`CASCADE_ICLOUD`).
    static var container: String? {
        (Bundle.main.object(forInfoDictionaryKey: "CascadeCloudContainer") as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    func open(to mac: PairedMac) async throws {
        try await meet(mac) { try await remote.join(mac, offer: $0, answer: $1) }
    }

    func redeem(_ invite: RemoteInvite, label: String, replaces: String?) async throws -> PairedMac {
        let sent = invite.invitation
        guard Date(timeIntervalSince1970: TimeInterval(sent.expires)) > .now else {
            throw RemoteError(message: String(localized: "This invitation has ended. Ask for a new one."))
        }
        let asking = PairedMac(id: sent.host, name: sent.name, address: sent.address, token: sent.token, place: invite.place)
        let token = try await meet(asking) { try await remote.redeem(asking, offer: $0, answer: $1, label: label, replaces: replaces) }
        return PairedMac(id: sent.host, name: sent.name, address: sent.address, token: token, place: invite.place)
    }

    private func meet<Value: Sendable>(_ mac: PairedMac, _ join: (RemoteOffer, RemoteAnswer) async throws -> Value) async throws -> Value {
        Self.log.notice("looking for a way through iCloud")
        let left = LeftOffer(offer: try await remote.offer(to: mac), place: mac.met)
        do {
            Self.log.notice("offer made, \(left.offer.candidates.count) addresses")
            try await place.leave(left)
            Self.log.notice("offer left in iCloud")
            let answer = try await wait(for: left)
            Self.log.notice("answered, \(answer.candidates.count) addresses")
            // Read: neither is of use to anyone from here.
            clear(left)
            let joined = try await join(left.offer, answer)
            Self.log.notice("connected directly")
            return joined
        } catch {
            Self.log.error("not connected\(Task.isCancelled ? ", given up" : "", privacy: .public): \(error.localizedDescription, privacy: .public)")
            Task.detached { [remote] in await remote.abandon(left.offer) }
            clear(left)
            throw error
        }
    }

    // Apart: a view that went away cancels the attempt, and its records still go.
    private func clear(_ left: LeftOffer) {
        Task.detached { [place] in await place.clear(left) }
    }

    private func wait(for left: LeftOffer) async throws -> RemoteAnswer {
        let clock = ContinuousClock(), until = clock.now + patience
        // One look that fails is not the end: the Mac may be about to answer.
        var failure: RendezvousError?
        while clock.now < until {
            var rest = pause
            do {
                if let answer = try await place.answer(to: left) { return answer }
                failure = nil
            } catch let error as RendezvousError {
                guard let retry = error.retry else { throw error }
                failure = error
                rest = max(pause, .seconds(retry))
            }
            try await Task.sleep(until: min(clock.now + rest, until), clock: clock)
        }
        if let failure { throw failure }
        throw RemoteError(message: String(localized: "Your Mac didn’t answer. Check that it’s awake with Cascade open and Connect from anywhere on in Settings → Remote."))
    }
}
