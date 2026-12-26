import Foundation
import Testing
@testable import Cascade

private let mac = PairedMac(id: "host", name: "Studio", address: "studio.local:8010", token: "token")

/// iCloud, with a Mac that answers on the given look, or never.
private actor Place: RendezvousStoring {
    private let answersOn: Int?
    private(set) var left: [LeftOffer] = []
    private(set) var cleared: [String] = []
    private var looks = 0
    private let fails: RendezvousError?
    /// `fails` is what every look before the answer ends in.
    init(answersOn: Int?, fails: RendezvousError? = nil) { self.answersOn = answersOn; self.fails = fails }
    func prepare(host: String) -> Set<String> { [] }
    func offers(host: String) -> [LeftOffer] { left }
    func reply(_ answer: RemoteAnswer, to left: LeftOffer) {}
    func invite(_ invitation: RemoteInvitation) throws -> URL { throw RendezvousError(message: "a Mac’s to do") }
    func remove(guest id: String, host: String) {}
    func guest(_ id: String, host: String) -> String? { nil }
    func leave(_ left: LeftOffer) { self.left.append(left) }
    func answer(to left: LeftOffer) throws -> RemoteAnswer? {
        looks += 1
        if answersOn.map({ looks >= $0 }) == true { return RemoteAnswer(candidates: ["203.0.113.9:4242"]) }
        if let fails { throw fails }
        return nil
    }
    func clear(_ left: LeftOffer) { cleared.append(left.offer.id) }
}

private actor Tunnel: Tunnelling {
    private(set) var tries = 0
    private(set) var replaced: String?
    private let failures: Int
    /// The first try never ends by itself.
    private let hangs: Bool
    init(failures: Int = 0, hangs: Bool = false) { self.failures = failures; self.hangs = hangs }
    func open(to mac: PairedMac) async throws {
        tries += 1
        if hangs, tries == 1 { try await Task.sleep(for: .seconds(60)) }
        if tries <= failures { throw RemoteError(message: "Your Mac didn’t answer.") }
    }
    func redeem(_ invite: RemoteInvite, label: String, replaces: String?) async throws -> PairedMac {
        try await open(to: mac)
        replaced = replaces
        return PairedMac(id: invite.invitation.host, name: invite.invitation.name, address: "", token: "own", place: invite.place)
    }
}

private actor Macs: MacStoring {
    private(set) var saved: [PairedMac]
    init(_ saved: [PairedMac] = []) { self.saved = saved }
    func load() -> [PairedMac] { saved }
    func save(_ macs: [PairedMac]) { saved = macs }
}

private struct Nowhere: Discovering {
    func browse() -> AsyncStream<[NearbyMac]> { AsyncStream { $0.finish() } }
}

private func invite(token: String = "ask", ends: TimeInterval = 60) -> RemoteInvite {
    RemoteInvite(invitation: .init(id: "sam", host: "host", name: "Studio", address: "studio.local:1", token: token, expires: Int(Date.now.timeIntervalSince1970 + ends)),
                 place: .init(zone: "invite-host-sam", owner: "_owner"))
}

@MainActor struct TunnelTests {
    @Test func theMacsAnswerIsJoinedAndNothingIsLeftInICloud() async throws {
        let remote = Remote(), place = Place(answersOn: 3)
        try await TunnelService(remote: remote, place: place, pause: .milliseconds(1)).open(to: mac)
        #expect(await remote.joined == [RemoteAnswer(candidates: ["203.0.113.9:4242"])])
        #expect(await place.left.map(\.place) == [.own("host")])
        for _ in 0..<100 where await place.cleared.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await place.cleared == ["offer"])
    }

    @Test func anInvitedDeviceMeetsTheMacWhereItWasInvited() async throws {
        let remote = Remote(), place = Place(answersOn: 1)
        let service = TunnelService(remote: remote, place: place, pause: .milliseconds(1))
        let paired = try await service.redeem(invite(), label: "iPhone", replaces: "before")
        #expect(await remote.replaced == "before")
        #expect(paired.token == "own" && paired.id == "host")
        // And from then on, across a relaunch.
        try await service.open(to: JSONDecoder().decode(PairedMac.self, from: JSONEncoder().encode(paired)))
        #expect(await place.left.map(\.place) == [invite().place, invite().place])
        await #expect(throws: RemoteError.self) { try await service.redeem(invite(ends: -1), label: "iPhone", replaces: nil) }
        await #expect(throws: RemoteError.self) { try await service.redeem(invite(token: "used"), label: "iPhone", replaces: nil) }
        // A Mac paired before invitations were is read as it was.
        let old = #"{"id":"host","name":"Studio","address":"studio.local:8010","token":"token"}"#
        #expect(try JSONDecoder().decode(PairedMac.self, from: Data(old.utf8)) == mac)
    }

    @Test func anInvitationPairsOnceItsMacAllowsItAndCanBeTriedAgain() async {
        let macs = Macs([mac])
        let remote = Remote(), reach = ReachStore(), tunnel = Tunnel(failures: 1)
        let connections = ConnectionsViewModel(remote: remote, store: macs, discovery: Nowhere(),
                                               roads: MacRoads(remote: remote, store: reach, defaults: nil))
        await connections.load()
        let model = InvitationViewModel(connections: connections) { .init(invite(), tunnel: tunnel) }
        await model.load()
        #expect(model.step == .ready && model.name == "Studio")
        #expect(await model.connect(label: "iPhone") == nil)
        #expect(model.step == .failed && connections.macs == [mac], "a refused one changes nothing")
        let paired = await model.connect(label: "iPhone")
        #expect(paired?.token == "own")
        #expect(connections.macs == [paired] && model.error == nil)
        #expect(await macs.saved == connections.macs)
        #expect(await tunnel.replaced == "token", "the Mac takes the earlier pairing away")
        #expect(await reach.saved["host"] == MacReach(addresses: ["studio.local:1"]))
        // Paired again by its QR code, it is still met where it was invited.
        try? await connections.add(PairedMac(id: "host", name: "Studio", address: "studio.local:1", token: "code"), reach: MacReach())
        #expect(connections.macs.first?.place == invite().place)
    }

    @Test func aMacThatNeverAnswersIsGivenUpOn() async {
        let remote = Remote(), place = Place(answersOn: nil)
        await #expect(throws: RemoteError.self) {
            try await TunnelService(remote: remote, place: place, patience: .milliseconds(30), pause: .milliseconds(1)).open(to: mac)
        }
        #expect(await remote.joined.isEmpty)
    }

    @Test func aLookThatFailsForNowIsTakenAgainAndAnyOtherEndsIt() async throws {
        let away = RendezvousError(message: "away", retry: 0), refused = RendezvousError(message: "refused")
        let remote = Remote()
        try await TunnelService(remote: remote, place: Place(answersOn: 3, fails: away), pause: .milliseconds(1)).open(to: mac)
        #expect(await remote.joined.count == 1)
        await #expect(throws: refused) {
            try await TunnelService(remote: remote, place: Place(answersOn: 3, fails: refused), pause: .milliseconds(1)).open(to: mac)
        }
        // Never back: that is told, not that the Mac kept silent.
        await #expect(throws: away) {
            try await TunnelService(remote: remote, place: Place(answersOn: nil, fails: away), patience: .milliseconds(30), pause: .milliseconds(1)).open(to: mac)
        }
        #expect(await remote.joined.count == 1)
    }

    @Test func aMacNoAddressReachesIsMetThroughICloudAndListenedToAtOnce() async throws {
        let remote = Remote(), tunnel = Tunnel()
        remote.downs = [away]
        let model = SessionsViewModel(mac: mac, remote: remote, tunnel: tunnel)
        let listening = Task { await model.monitor { _ in } }
        defer { listening.cancel() }
        try await until { remote.feeds == 2 }
        remote.events.continuation.yield(RemoteChanges(full: true, road: "direct"))
        try await until { model.snapshot != nil }
        #expect(await tunnel.tries == 1)
        #expect(model.problem == nil && !model.unreachable && !model.reaching)
    }

    @Test func aMacNotMetEitherSaysWhyAndIsTriedAgain() async throws {
        let remote = Remote(), tunnel = Tunnel(failures: 1)
        remote.downs = [away, away]
        let model = SessionsViewModel(mac: mac, remote: remote, tunnel: tunnel)
        let listening = Task { await model.monitor { _ in } }
        defer { listening.cancel() }
        try await until { model.problem == "Your Mac didn’t answer." }
        #expect(model.discoveryAttempt != nil, "looked for on this network meanwhile")
        try await until { model.retry(); return remote.feeds == 3 }
        #expect(await tunnel.tries == 2)
    }

    @Test func theDevicesListIsToldHowAMacStands() async throws {
        let remote = Remote(), tunnel = Tunnel(failures: 1)
        let roads = MacRoads(remote: remote, store: ReachStore(), defaults: nil)
        remote.downs = [away, away]
        #expect(roads.links["host"] == nil, "nothing is known before it is listened to")
        let model = SessionsViewModel(mac: mac, remote: remote, roads: roads, tunnel: tunnel)
        let listening = Task { await model.monitor { _ in } }
        defer { listening.cancel() }
        try await until { roads.links["host"] == .away("Your Mac didn’t answer.") }
        try await until { model.retry(); return remote.feeds == 3 }
        #expect(roads.links["host"] == .connecting)
        remote.events.continuation.yield(RemoteChanges(full: true, road: "direct"))
        try await until { roads.links["host"] == .connected("direct") }
        await roads.moved()
        #expect(roads.links["host"] == .connecting, "what worked on the last network says nothing of this one")
        listening.cancel()
        await roads.keep(nil, for: "host")
        #expect(roads.links["host"] == nil)
    }

    @Test func aMacIsMetWhileItsAddressesAreStillTried() async throws {
        let remote = Remote(), tunnel = Tunnel()
        remote.hangs = 1
        let model = SessionsViewModel(mac: mac, remote: remote, tunnel: tunnel, headStart: .milliseconds(20))
        let listening = Task { await model.monitor { _ in } }
        defer { listening.cancel() }
        try await until { remote.feeds == 2 }
        #expect(await tunnel.tries == 1)
        #expect(model.error == nil, "nothing failed")
    }

    @Test func aMacThatAnswersInTimeIsNotLookedForInICloud() async throws {
        let remote = Remote(), tunnel = Tunnel()
        let model = SessionsViewModel(mac: mac, remote: remote, tunnel: tunnel, headStart: .milliseconds(60))
        let listening = Task { await model.monitor { _ in } }
        defer { listening.cancel() }
        remote.events.continuation.yield(RemoteChanges(full: true, road: "local"))
        try await until { model.eventsLive }
        try await Task.sleep(for: .milliseconds(120))
        #expect(await tunnel.tries == 0)
    }

    @Test func aNewNetworkEndsTheTriesOfTheLast() async throws {
        let remote = Remote()
        remote.hangs = 1
        let model = SessionsViewModel(mac: mac, remote: remote, tunnel: Tunnel(), headStart: .seconds(60))
        let listening = Task { await model.monitor { _ in } }
        defer { listening.cancel() }
        try await until { remote.feeds == 1 }
        model.retry()
        try await until { remote.feeds == 2 }
    }

    @Test func aNewNetworkStartsTheMeetingOver() async throws {
        let remote = Remote(), tunnel = Tunnel(hangs: true)
        remote.downs = [away, away]
        let model = SessionsViewModel(mac: mac, remote: remote, tunnel: tunnel)
        let listening = Task { await model.monitor { _ in } }
        defer { listening.cancel() }
        try await until { model.reaching }
        #expect(model.problem == "Connecting to your Mac from this network…")
        try await until { await tunnel.tries == 1 }
        model.retry()
        try await until { remote.feeds == 3 }
        #expect(await tunnel.tries == 2)
    }

    @Test func aMacBackAtItsAddressIsNotWaitedForInICloud() async throws {
        let remote = Remote(), tunnel = Tunnel(hangs: true)
        remote.downs = [away]
        let model = SessionsViewModel(mac: mac, remote: remote, tunnel: tunnel, knocking: .milliseconds(20))
        let listening = Task { await model.monitor { _ in } }
        defer { listening.cancel() }
        try await until { remote.feeds == 2 }
        #expect(await tunnel.tries == 1)
        #expect(!model.reaching)
    }

    @Test func aMacThatRefusesIsNotLookedForElsewhere() async throws {
        let remote = Remote(), tunnel = Tunnel()
        let revoked = "Access was revoked. Pair this Mac again."
        remote.downs = [RemoteError(message: revoked)]
        await remote.disconnect(revoked)
        let model = SessionsViewModel(mac: mac, remote: remote, tunnel: tunnel)
        var told = 0
        let listening = Task { await model.monitor { _ in told += 1 } }
        defer { listening.cancel() }
        try await until { told == 1 }
        #expect(model.problem == revoked && !model.unreachable)
        #expect(await tunnel.tries == 0)
    }
}

private let away = RemoteError(message: "Can’t reach this Mac.", unreachable: true)

@MainActor private func until(_ met: () async -> Bool) async throws {
    for _ in 0..<500 {
        if await met() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    Issue.record("it never came about")
}
