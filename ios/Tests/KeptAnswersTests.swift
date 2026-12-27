import Foundation
import Testing
@testable import Cascade

@MainActor struct KeptAnswersTests {
    private let mac = PairedMac(id: "host", name: "Studio", address: "studio.local:8010", token: "token")
    private let kept = KeptAnswers(folder: .temporaryDirectory.appending(path: UUID().uuidString))

    @Test func tasksAreShownBeforeTheMacAnswersAndNothingOfThemSeemsToRun() async throws {
        let remote = Remote()
        let first = SessionsViewModel(mac: mac, remote: remote, kept: kept)
        #expect(first.snapshot == nil)
        let listening = Task { await first.monitor { _ in } }
        remote.events.continuation.yield(RemoteChanges(full: true))
        try await until { first.answered }
        listening.cancel()
        try await until { kept.list(mac.id) != nil }

        let second = SessionsViewModel(mac: mac, remote: Remote(), kept: kept)
        #expect(second.snapshot?.tasks == first.snapshot?.tasks && second.snapshot?.tasks.isEmpty == false)
        #expect(second.snapshot?.states.isEmpty == true && !second.answered)
        await second.refresh(RemoteChanges(status: true))
        #expect(second.answered && second.snapshot == first.snapshot, "the first answer is the whole of it")

        let roads = MacRoads(remote: remote, store: ReachStore(), defaults: nil, kept: kept)
        await roads.keep(nil, for: mac.id)
        #expect(kept.list(mac.id) == nil, "gone with the Mac")
        // What still showed it is left only now.
        kept.keep(.init(projects: [], tasks: [], chats: []), for: mac.id, pairing: 0)
        #expect(kept.list(mac.id) == nil, "and stays gone")
        kept.keep(.init(projects: [], tasks: [], chats: []), for: mac.id, pairing: kept.pairing(mac.id))
        #expect(kept.list(mac.id) != nil, "until it is paired again")
    }

    @Test func aConversationSeenBeforeIsOnScreenAtOnceAndNotSentAgain() async throws {
        let remote = Remote(), sessions = SessionsViewModel(mac: mac, remote: remote)
        await sessions.refresh()
        let session = try #require(sessions.snapshot?.tasks.first)
        kept.keep(Transcript(revision: await remote.transcriptVersion, snapshot: "seen before"), of: session, for: mac.id, pairing: 0)
        let chat = ConversationViewModel(mac: mac, session: session, remote: remote, kept: kept)
        let watching = Task { await chat.watch(sessions) }
        defer { watching.cancel() }
        try await until { await !remote.cursors.isEmpty }
        #expect(await remote.cursors.first == remote.transcriptVersion, "asked for only what is newer")
        #expect(chat.snapshot == "seen before")
    }

    @Test func aLongConversationIsReadFromItsEndAndOlderMessagesWhenAskedFor() async throws {
        let remote = Remote(), sessions = SessionsViewModel(mac: mac, remote: remote), turns = (0..<70).map { "t\($0)" }
        await remote.have(turns: turns)
        await sessions.refresh()
        let session = try #require(sessions.snapshot?.tasks.first)
        let chat = ConversationViewModel(mac: mac, session: session, remote: remote, kept: kept)
        await chat.refresh()
        #expect(chat.snapshot == turns[50...].joined(separator: " ") && chat.older == .more)
        let first = chat.revision
        await chat.loadOlder()
        #expect(chat.snapshot == turns[10...].joined(separator: " ") && chat.older == .more)
        #expect(chat.revision != first, "another page of the same revision")
        // What is written next comes to the same part.
        await chat.refresh()
        #expect(chat.snapshot == turns[10...].joined(separator: " "))
        await chat.loadOlder()
        #expect(chat.snapshot == turns.joined(separator: " ") && chat.older == .none)
        await chat.loadOlder()
        #expect(await remote.parts == [.init(last: 20), .init(last: 40, from: "t50"), .init(last: 0, from: "t10"), .init(last: 40, from: "t10")])
    }

    @Test func olderMessagesComeWhileOneSentHereIsStillOnItsWay() async throws {
        let remote = Remote(), sessions = SessionsViewModel(mac: mac, remote: remote), turns = (0..<70).map { "t\($0)" }
        await remote.have(turns: turns)
        await sessions.refresh()
        let chat = ConversationViewModel(mac: mac, session: try #require(sessions.snapshot?.tasks.first), remote: remote, kept: kept)
        await chat.refresh()
        chat.draft = "run the tests"
        await chat.send(run: "live")
        #expect(chat.sent.count == 1 && chat.sendError == nil)
        await chat.loadOlder()
        #expect(chat.snapshot == turns[10...].joined(separator: " ") && chat.older == .more)
    }

    @Test func aReadOvertakenByAnotherIsNotTakenForTheMacsAnswer() async throws {
        let model = SessionsViewModel(mac: mac, remote: Remote())
        let first = Task { await model.refresh() }, second = Task { await model.refresh() }
        #expect(await [first.value, second.value] == [false, true])
        let wanted = Task { await model.reload(); return model.answered }
        async let _ = model.refresh()
        #expect(await wanted.value)
    }

    @Test func onlyTheLatestConversationsAreKept() throws {
        for index in 0..<25 {
            let session = Session(id: "chat:\(index)", projectId: "p", name: "", title: "", branch: "", worktree: "", cli: "", chatID: "\(index)")
            kept.keep(Transcript(revision: "1", snapshot: "\(index)"), of: session, for: mac.id, pairing: 0)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: kept.folder.appending(path: mac.id).path()).count == 20)
    }

    private func until(_ met: () async -> Bool) async throws {
        for _ in 0..<500 {
            if await met() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("it never came about")
    }
}
