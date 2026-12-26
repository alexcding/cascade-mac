import SwiftUI
import Testing
@testable import Cascade

private let id = String(repeating: "ab", count: 32)
private let token = String(repeating: "cd", count: 32)
private let studio = PairedMac(id: id, name: "Studio", address: "192.168.1.5:8010", token: "own")

private func text(_ more: String = "&at=192.168.1.5:8010&at=100.64.0.2:8010",
                  until: Date = .now + 300) -> String {
    "cascade-pair://mac?id=\(id)&name=Sam%E2%80%99s%20Mac&token=\(token)&until=\(Int(until.timeIntervalSince1970))\(more)"
}

/// The news in iCloud.
private actor News: NewsCarrying {
    private(set) var places = [RemotePlace]()
    private var kept = [RemotePlace: RemoteNews]()
    private var failing = false
    func fail(_ failing: Bool) { self.failing = failing }
    func leave(_ news: RemoteNews, at place: RemotePlace) { kept[place] = news }
    func tell(_ news: RemoteNews, clients: [String], host: String) {}
    func subscribe(to place: RemotePlace) throws {
        if failing { throw RendezvousError(message: "no place") }
        places.append(place)
    }
    func latest(at place: RemotePlace) -> RemoteNews? { kept[place] }
}

/// The app's root as it is with Settings over the tasks.
private struct Root: View {
    let app: AppCoordinator
    let connections: ConnectionsViewModel
    let container: AppContainer

    var body: some View {
        ZStack {
            SessionsView(connections: connections, app: app, container: container)
            if app.settings { NavigationStack { ConnectionsView(model: connections, coordinator: app) } }
        }
        // A window of a test has no scene of SwiftUI's to say so.
        .environment(\.scenePhase, .active)
    }
}

@MainActor struct RoadsTests {
    private let remote = Remote()
    private let store = Store()
    private let reach = ReachStore()
    private var container: AppContainer {
        AppContainer(remote: remote, store: store, discovery: Discovery(), reach: reach)
    }

    @Test func aPairingLinkSaysWhoTheMacIsAndWhereItIsMet() throws {
        let link = try #require(PairingLink(" \(text())\n"))
        #expect(link.id == id && link.token == token && link.name == "Sam’s Mac")
        #expect(link.reach == MacReach(addresses: ["192.168.1.5:8010", "100.64.0.2:8010"]))
        #expect(link.mac(token: "own").address == "192.168.1.5:8010")
        // Nowhere to meet it, another link, no link at all, and a certificate that is none.
        #expect(PairingLink(text("")) == nil)
        #expect(PairingLink("https://example.com/?id=\(id)") == nil)
        #expect(PairingLink("hello there") == nil)
        #expect(PairingLink(text().replacingOccurrences(of: id, with: "abc")) == nil)
    }

    @Test func aQRCodePairsAndReplacesTheEarlierPairing() async throws {
        try await store.save([PairedMac(id: id, name: "Studio", address: "old:1", token: "before")])
        let connections = container.connections()
        await connections.load()
        let link = try #require(PairingLink(text()))
        let model = container.invitation(.code(link), connections: connections)
        await model.load()
        #expect(model.step == .ready && model.name == "Sam’s Mac")
        let mac = await model.connect(label: "iPhone")
        #expect(mac?.token == "own")
        #expect(await remote.replaced == "before", "the Mac takes the earlier pairing away")
        #expect(await store.saved.map(\.token) == ["own"])
        #expect(await reach.saved[id] == link.reach)
        #expect(await remote.known[id] == link.reach)

        await connections.forget(id)
        #expect(await reach.saved.isEmpty)
        #expect(await remote.left == [id], "what is open to it is closed")
    }

    @Test func aQRCodeRefusedOrPastItsTimePairsNothing() async throws {
        let connections = container.connections()
        await connections.load()
        let before = connections.macs
        await remote.refuse(true)
        let refused = container.invitation(.code(try #require(PairingLink(text()))), connections: connections)
        await refused.load()
        #expect(await refused.connect(label: "iPhone") == nil)
        #expect(refused.step == .failed && refused.error == "The Mac didn’t let this device in.")
        #expect(await remote.asks == 1)

        let late = container.invitation(.code(try #require(PairingLink(text(until: .now - 1)))), connections: connections)
        await late.load()
        #expect(await late.connect(label: "iPhone") == nil)
        #expect(late.step == .failed)
        #expect(await remote.asks == 1, "one past its time is not asked with")
        #expect(connections.macs == before)
    }

    @Test func aLinkScannedInThePairingSheetIsShownOnceThatHasGone() throws {
        let app = AppCoordinator()
        let link = try #require(PairingLink(text()))
        app.pairing = true
        app.open(.code(link))
        #expect(!app.pairing && app.request == nil)
        app.pairingClosed()
        #expect(app.request == .code(link))
    }

    @Test func aMacThatAnswersIsAskedHowElseItIsReached() async throws {
        let roads = container.roads
        await roads.load()
        let known = MacReach(addresses: ["10.0.0.2:1"])
        await remote.tell(known)
        roads.lost(studio, RemoteError(message: "Lost.", why: "timed out", dropped: .init(road: "direct", seconds: 42)))
        await roads.connected(studio)
        #expect(await reach.saved == [id: known])
        #expect(await remote.known == [id: known])
        #expect(await remote.reported.map(\.why) == ["timed out"])
        await roads.connected(studio)
        #expect(await remote.reported.count == 1, "each is told once")
        #expect(await remote.notes.isEmpty, "nothing to say of notifications nobody asked for")
    }

    @Test func losingAConnectionIsKeptAndTryingAgainIsOneLine() async throws {
        let defaults = try #require(UserDefaults(suiteName: "roads-\(UUID())"))
        let roads = MacRoads(remote: remote, store: reach, defaults: defaults)
        roads.answers(studio, by: "direct")
        #expect(roads.current[id] == "direct")
        roads.lost(studio, RemoteError(message: "Lost.", why: "reset", dropped: .init(road: "direct", seconds: 9)))
        #expect(roads.current[id] == nil)
        for _ in 0..<5 { roads.lost(studio, RemoteError(message: "Can’t reach the Mac.", unreachable: true)) }
        #expect(roads.drops.map(\.times) == [5, 1])
        roads.unmet(studio, "no direct way")
        roads.lost(studio, RemoteError(message: "Can’t reach the Mac.", unreachable: true))
        #expect(roads.drops.map(\.unmet) == ["no direct way", nil] && roads.drops[0].times == 6)
        for index in 0..<60 { roads.lost(studio, RemoteError(message: "\(index)")) }
        #expect(roads.drops.count == 50 && roads.drops.first?.why == "59")
        #expect(MacRoads(remote: remote, store: reach, defaults: defaults).drops == roads.drops)
    }

    @Test func theTransportIsToldOfANewNetwork() async throws {
        let roads = MacRoads(remote: remote, store: reach, defaults: nil)
        await roads.load()
        await roads.moved()
        #expect(await remote.moves == 1 && roads.moves == 1)
    }

    @Test func eachMacIsToldThatNotificationsAreWantedAndWhenTheyStop() async throws {
        let defaults = try #require(UserDefaults(suiteName: "roads-\(UUID())"))
        let news = News()
        let roads = MacRoads(remote: remote, store: reach, news: news, defaults: defaults)
        await roads.connected(studio)
        #expect(await remote.notes.isEmpty, "never wanted: nothing to say")
        await roads.notifications(true, for: [studio])
        await roads.connected(studio)
        #expect(await remote.notes == [true])
        #expect(await news.places == [.own(id)])
        // Turned off with the Mac away since: it is told once it answers.
        let later = MacRoads(remote: remote, store: reach, news: news, defaults: defaults)
        await later.connected(studio)
        #expect(await remote.notes == [true, false])
        await later.connected(studio)
        #expect(await remote.notes.count == 2)
    }

    @Test func aMacPairedAgainIsToldAgainAndOneForgottenIsToldToStop() async throws {
        let defaults = try #require(UserDefaults(suiteName: "roads-\(UUID())"))
        defaults.set(true, forKey: "notifications")
        let roads = MacRoads(remote: remote, store: reach, news: News(), defaults: defaults)
        await roads.connected(studio)
        await roads.connected(PairedMac(id: studio.id, name: studio.name, address: studio.address, token: "newer"))
        #expect(await remote.notes == [true, true])
        await roads.silence(studio)
        await roads.silence(studio)
        #expect(await remote.notes == [true, true, false])
    }

    @Test func aMacICloudCannotTellOfIsNotAskedToAndTheReasonIsShown() async throws {
        let news = News()
        let roads = MacRoads(remote: remote, store: reach, news: news, defaults: nil)
        await news.fail(true)
        await roads.notifications(true, for: [studio])
        #expect(await remote.notes.isEmpty && roads.newsError == "no place")
        await news.fail(false)
        await roads.connected(studio)
        #expect(await remote.notes == [true] && roads.newsError == nil)
    }

    @Test func aTappedNotificationOpensTheLatestTaskOfItsMac() async throws {
        let news = News(), roads = MacRoads(remote: remote, store: reach, news: news, defaults: nil)
        let sams = RemotePlace(zone: "invite-x-sam", owner: "_sam"), kims = RemotePlace(zone: "invite-y-kim", owner: "_kim")
        let macs = [studio, PairedMac(id: "sam", name: "Sam’s", address: "", token: "s", place: sams),
                    PairedMac(id: "kim", name: "Kim’s", address: "", token: "k", place: kims)]
        await news.leave(.init(task: "mine", asks: true, at: .now), at: .own(id))
        await news.leave(.init(task: "old", asks: true, at: .now - 60), at: sams)
        await news.leave(.init(task: "new", asks: false, at: .now - 5), at: kims)
        #expect(await roads.latest(of: macs, zone: RemotePlace.own(id).zone) == .init(mac: id, task: "mine"))
        #expect(await roads.latest(of: macs, zone: nil) == .init(mac: "kim", task: "new"))
        #expect(await roads.latest(of: macs, zone: "remote-gone") == nil)
    }

    @Test func aMacForgottenWhileAwayIsToldToStopOnceItCanBe() async throws {
        let defaults = try #require(UserDefaults(suiteName: "roads-\(UUID())"))
        let roads = MacRoads(remote: remote, store: reach, news: News(), defaults: defaults)
        let known = MacReach(addresses: ["10.0.0.2:1"])
        await roads.keep(known, for: id)
        await roads.notifications(true, for: [studio])
        await remote.goAway(RemoteError(message: "Can’t reach this Mac.", unreachable: true))
        await roads.silence(studio)
        await roads.keep(nil, for: id)
        #expect(await reach.silences.map(\.mac) == [studio])
        #expect(await reach.saved.isEmpty)
        #expect(await remote.known == [id: known], "still reached, though no longer listed")

        // Launched again, with the Mac still away and then back.
        let later = MacRoads(remote: remote, store: reach, news: News(), defaults: defaults)
        await later.load()
        await later.silenceForgotten()
        #expect(await remote.notes == [true])
        await remote.goAway(nil)
        await later.silenceForgotten()
        #expect(await remote.notes == [true, false])
        #expect(await reach.silences.isEmpty)
        #expect(await remote.known.isEmpty)
    }

    @Test func aForgottenMacThatRefusesOrNeverComesBackIsDoneWith() async throws {
        let defaults = try #require(UserDefaults(suiteName: "roads-\(UUID())"))
        let away = RemoteError(message: "Can’t reach this Mac.", unreachable: true)
        for (error, days) in [(RemoteError(message: "Access was revoked."), 0.0), (away, 31)] {
            let roads = MacRoads(remote: remote, store: reach, news: News(), defaults: defaults)
            await remote.goAway(nil)
            await roads.notifications(true, for: [studio])
            await remote.goAway(away)
            await roads.silence(studio)
            #expect(await reach.silences.count == 1)
            await remote.goAway(error)
            await roads.silenceForgotten(now: .now + days * 24 * 3600)
            #expect(await reach.silences.isEmpty)
        }
    }

    @Test func aTappedNotificationOpensItsTaskThoughBothMacsWereRead() async throws {
        let app = AppCoordinator()
        let other = PairedMac(id: "other", name: "Mini", address: "mini.local:1", token: "mini")
        let directory = SessionDirectory(macs: [studio, other], app: app, container: container)
        for host in directory.hosts { await host.model.refresh() }
        let task = try #require(directory.hosts[0].model.snapshot?.tasks.first)
        app.focus(other)
        app.wanted = .init(mac: id, task: task.id)
        directory.showWanted()
        #expect(app.macID == id && app.wanted == nil)
        #expect(directory.hosts[0].workspace.selected?.id == task.id)
    }

    @Test func pickingAnotherMacGivesUpATappedNotificationsTask() async throws {
        let app = AppCoordinator()
        let other = PairedMac(id: "other", name: "Mini", address: "mini.local:1", token: "mini")
        let directory = SessionDirectory(macs: [studio, other], app: app, container: container)
        app.focus(other)
        app.wanted = .init(mac: id, task: "s")
        directory.showWanted()
        #expect(app.macID == id && app.wanted != nil, "waits for its Mac to answer")
        directory.select(Session(id: "t", projectId: "p", name: "Other", title: "", branch: "b", worktree: "/w", cli: "test-agent"), on: directory.hosts[1])
        directory.showWanted()
        #expect(app.macID == "other" && app.wanted == nil)
    }

    @Test func aLinkNeverReplacesAListThatCouldNotBeRead() async throws {
        await store.lock(true)
        let connections = container.connections()
        await connections.load()
        #expect(connections.error != nil)
        await #expect(throws: (any Error).self) { try await connections.add(studio, reach: MacReach(addresses: [])) }
        #expect(await store.saved.map(\.id) == ["host"])
        await store.lock(false)
        try await connections.add(studio, reach: MacReach(addresses: []))
        #expect(await store.saved.map(\.id) == [id, "host"])
    }

    @Test func everyMacIsListenedToWhileTheDevicesAreShown() async throws {
        let other = PairedMac(id: "other", name: "Mini", address: "mini.local:1", token: "mini")
        try await store.save([studio, other])
        let container = container
        let connections = container.connections()
        await connections.load()
        let app = AppCoordinator()
        app.restore(connections, lastMacID: "")
        app.settings = true
        let directory = SessionDirectory(macs: connections.macs, app: app, container: container)
        #expect(directory.monitored.isEmpty, "the rest of Settings needs none")
        app.showingDevices = true
        #expect(directory.monitored.count == 2)
        app.settings = false
        #expect(directory.monitored.map(\.model.mac.id) == [id], "Settings has closed")
        app.showingDevices = false

        // On screen: the tasks listen while Settings is over them.
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: Root(app: app, connections: connections, container: container))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        for _ in 0..<300 where await remote.feeds < 1 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await remote.feeds == 1)
        app.settings = true
        for _ in 0..<300 where await remote.feeds < 3 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await remote.feeds == 3 && app.showingDevices)
        #expect(Set(connections.roads.links.keys) == [id, "other"])
    }

    @Test func aTaskUnderSettingsIsNotRead() async throws {
        try await store.save([studio])
        let container = container
        let connections = container.connections()
        await connections.load()
        let app = AppCoordinator()
        app.restore(connections, lastMacID: "")
        app.wanted = .init(mac: id, task: "s")
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: Root(app: app, connections: connections, container: container))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        remote.events.continuation.yield(RemoteChanges(full: true))
        for _ in 0..<500 where await remote.cursors.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await remote.cursors.count >= 2)
        app.settings = true
        try await Task.sleep(for: .milliseconds(700))
        let read = await remote.cursors.count
        try await Task.sleep(for: .milliseconds(1500))
        #expect(await remote.cursors.count == read)
        app.settings = false
        for _ in 0..<500 where await remote.cursors.count == read { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await remote.cursors.count > read)
    }

    @Test func theMacOnScreenIsListenedToWhateverTheViewsDo() async throws {
        let connections = container.connections()
        await connections.load()
        let app = AppCoordinator()
        app.restore(connections, lastMacID: "")
        let directory = SessionDirectory(macs: connections.macs, app: app, container: container)
        directory.listen(true, connections: connections)
        directory.listen(true, connections: connections)
        for _ in 0..<200 where await remote.feeds < 1 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await remote.feeds == 1, "asked twice, listened to once")

        // Paired again from Settings: the tasks come up with another of its Mac.
        app.settings = true
        directory.listen(true, connections: connections)
        let link = try #require(PairingLink(text().replacingOccurrences(of: id, with: String(repeating: "ef", count: 32))))
        try await connections.add(link.mac(token: "own"), reach: link.reach)
        app.paired(link.mac(token: "own"))
        directory.sync(connections.macs)
        directory.listen(true, connections: connections)
        for _ in 0..<200 where await remote.feeds < 2 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await remote.feeds == 2)
        directory.listen(false, connections: connections)
    }
}
