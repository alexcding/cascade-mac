import Foundation
import Testing
@testable import Cascade

/// iCloud, as the two sides see it: offers handed over once, answers kept, a place for each guest.
private actor Place: RendezvousStoring, NewsCarrying {
    private var left: [LeftOffer] = []
    private(set) var answers: [String: RemoteAnswer] = [:]
    private(set) var prepared: [String] = []
    private(set) var invited: [RemoteInvitation] = []
    private(set) var guests: Set<String> = []
    private(set) var looks = 0
    private var failure: RendezvousError?

    init(guests: Set<String> = []) { self.guests = guests }
    func fail(_ message: String?) { failure = message.map { RendezvousError(message: $0) } }
    func prepare(host: String) throws -> Set<String> { if let failure { throw failure }; prepared.append(host); return guests }
    func offers(host: String) -> [LeftOffer] {
        looks += 1
        defer { left.removeAll { $0.offer.host == host } }
        return left.filter { $0.offer.host == host }
    }
    func reply(_ answer: RemoteAnswer, to left: LeftOffer) { answers["\(left.place.zone) \(left.offer.id)"] = answer }
    func invite(_ invitation: RemoteInvitation) throws -> URL {
        if let failure { throw failure }
        invited.append(invitation); guests.insert(invitation.id)
        return URL(string: "https://www.icloud.com/share/one")!
    }
    func remove(guest id: String, host: String) { guests.remove(id) }
    func guest(_ id: String, host: String) -> String? { nil }
    func leave(_ left: LeftOffer) { self.left.append(left) }
    func answer(to left: LeftOffer) -> RemoteAnswer? { answers["\(left.place.zone) \(left.offer.id)"] }
    func clear(_ left: LeftOffer) {}
    private(set) var told: [String] = []
    func tell(_ news: RemoteNews, clients: [String], host: String) throws {
        if let failure { throw failure }
        told.append("\(host) \(news.task) \(news.asks) \(clients)")
    }
    func subscribe(to place: RemotePlace) {}
    func latest(at place: RemotePlace) -> RemoteNews? { nil }
}

private func offer(_ id: String, proof: String = "good", at place: RemotePlace = .own("mac")) -> LeftOffer {
    LeftOffer(offer: RemoteOffer(id: id, host: "mac", candidates: ["198.51.100.1:1"], expires: UInt64(Date.now.timeIntervalSince1970) + 90, proof: proof), place: place)
}

@MainActor private func eventually(_ what: () async -> Bool) async -> Bool {
    for _ in 0..<200 {
        if await what() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return false
}

@MainActor struct RemoteMeetingTests {
    @Test func aPushHasTheOfferAnsweredAndARefusedOneIsNot() async {
        let place = Place()
        let meeting = RemoteMeeting(store: place, interval: .seconds(600))
        meeting.start(host: "mac", service: FakeRemote())
        #expect(await eventually { await place.looks == 1 })
        await place.leave(offer("one"))
        await place.leave(offer("two", proof: "bad"))
        await place.leave(offer("three", at: .guest("sam", of: "mac")))
        meeting.look()
        #expect(await eventually { await place.answers["remote-mac one"] != nil })
        #expect(await eventually { await place.answers["invite-mac-sam three"] != nil }, "answered where it was left")
        #expect(await place.answers["remote-mac two"] == nil)
        meeting.stop()
    }

    @Test func itLooksWithoutPushesAndStopsWhenRemoteIsOff() async throws {
        let place = Place()
        let meeting = RemoteMeeting(store: place, interval: .milliseconds(20))
        meeting.start(host: "mac", service: FakeRemote())
        #expect(await eventually { await place.looks > 2 })
        #expect(await place.prepared == ["mac"], "its place is made once")
        meeting.stop()
        try await Task.sleep(for: .milliseconds(60))
        let looks = await place.looks
        try await Task.sleep(for: .milliseconds(100))
        #expect(await place.looks == looks)
    }

    @Test func offersAreLookedForOftenWhileAPhoneIsNear() async throws {
        let place = Place()
        let meeting = RemoteMeeting(store: place, interval: .seconds(600), closely: .milliseconds(20))
        meeting.start(host: "mac", service: FakeRemote())
        #expect(await eventually { await place.looks == 1 })
        try await Task.sleep(for: .milliseconds(80))
        #expect(await place.looks == 1)
        meeting.near(true)
        #expect(await eventually { await place.looks > 4 })
        meeting.near(false)
        let looks = await place.looks
        #expect(await eventually { await place.looks > looks + 3 }, "one that just left may ask from elsewhere")
        meeting.stop()
    }

    @Test func aProblemIsSaidAndGoesOnceICloudAnswers() async {
        let place = Place()
        await place.fail("Sign in to iCloud")
        let meeting = RemoteMeeting(store: place, interval: .milliseconds(20))
        meeting.start(host: "mac", service: FakeRemote())
        #expect(await eventually { meeting.problem == "Sign in to iCloud" })
        await place.fail(nil)
        #expect(await eventually { meeting.problem == nil })
        meeting.stop()
    }

    @Test func aPlaceIsKeptForEachGuestAndInvitationAndNoOther() async {
        let place = Place(guests: ["client", "invited", "removed", "before"]), service = FakeRemote()
        service.set(invitations: [.init(id: "invited", expires: 1)], clients: [.init(id: "client", label: "", createdAt: ""), .init(id: "again", label: "", createdAt: "", place: "before")])
        let meeting = RemoteMeeting(store: place, interval: .seconds(600))
        meeting.start(host: "mac", service: service)
        #expect(await eventually { await place.guests == ["client", "invited", "before"] }, "one that paired again is met where it was")
        service.set(invitations: [], clients: [.init(id: "client", label: "", createdAt: "")])
        meeting.changed()
        #expect(await eventually { await place.guests == ["client"] })
        meeting.stop()
    }

    @Test func aBuildThatMayNotMakeInvitationsAsksICloudForNone() async {
        let place = Place(), service = FakeRemote()
        let meeting = RemoteMeeting(store: place, canInvite: false, interval: .seconds(600))
        meeting.start(host: "mac", service: service)
        await #expect(throws: RendezvousError.self) { try await meeting.invite(name: "Studio", address: "studio.local:1") }
        #expect(await place.invited.isEmpty)
        #expect(!service.calls.contains { $0.contains("guest") })
        meeting.stop()
    }

    @Test func anInvitationIsSharedAndOneThatCannotBeIsTakenBack() async throws {
        let place = Place(), service = FakeRemote()
        let meeting = RemoteMeeting(store: place, interval: .seconds(600))
        await #expect(throws: RendezvousError.self) { try await meeting.invite(name: "Studio", address: "studio.local:1") }
        meeting.start(host: "mac", service: service)
        _ = try await meeting.invite(name: "Studio", address: "studio.local:1")
        #expect(await place.invited == [RemoteInvitation(id: "guest", host: "mac", name: "Studio", address: "studio.local:1", token: "ask", expires: 100)])
        await place.fail("iCloud is full")
        await #expect(throws: RendezvousError.self) { try await meeting.invite(name: "Studio", address: "studio.local:1") }
        #expect(service.calls.last == "cancel guest")
        meeting.stop()
    }

    @Test func newsIsToldThroughICloudWhileDevicesMayConnect() async {
        let place = Place()
        let meeting = RemoteMeeting(store: place, news: place, interval: .seconds(600))
        await meeting.tell(task: "t", asks: true, clients: ["sam"])
        #expect(await place.told.isEmpty, "off, nothing is told")
        meeting.start(host: "mac", service: FakeRemote())
        await meeting.tell(task: "t", asks: true, clients: ["sam"])
        #expect(await place.told == [#"mac t true ["sam"]"#])
        meeting.stop()
    }

    @Test func anInvitationsLinkShowsInSettingsUntilItIsUsed() async throws {
        let place = Place(), remote = FakeRemote()
        let meeting = RemoteMeeting(store: place, interval: .seconds(600))
        meeting.start(host: "mac", service: remote)
        let model = RemoteSettingsViewModel(makeBrowser: { nil }, name: { "This Mac" })
        model.meeting = meeting
        model.connect(remote)
        model.setActive(true)
        #expect(await eventually { model.address != nil })
        await model.invite()
        #expect(model.invitationLink?.host() == "www.icloud.com")
        #expect(await eventually { model.invitations.map(\.id) == ["guest"] })
        remote.set(invitations: [])
        model.receive(ServerEvent(type: "remote-invitations", projectId: nil, id: nil))
        #expect(await eventually { model.invitationLink == nil })
        model.setActive(false)
        meeting.stop()
    }

    @Test func anOfferStandsAMinutePastItsTimeForClocksThatDiffer() {
        func offer(_ seconds: TimeInterval) -> RemoteOffer {
            RemoteOffer(id: "a", host: "mac", candidates: [], expires: UInt64(Date.now.timeIntervalSince1970 + seconds), proof: "")
        }
        #expect(offer(-30).standing && !offer(-90).standing)
    }

    @Test func anOfferCrossesAsTheTransportMadeIt() throws {
        // As `punch::Offer` writes it.
        let json = #"{"id":"a1","host":"mac","candidates":["203.0.113.9:4242","[2001:db8::1]:9"],"expires":1798200000,"proof":"ff"}"#
        let read = try JSONDecoder().decode(RemoteOffer.self, from: Data(json.utf8))
        #expect(read.candidates == ["203.0.113.9:4242", "[2001:db8::1]:9"] && read.expires == 1_798_200_000)
        #expect(try JSONDecoder().decode(RemoteOffer.self, from: JSONEncoder().encode(read)) == read)
    }
}
