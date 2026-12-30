import Foundation
import Testing

/// Settings → Notifications: the kinds, the agents' notices on the Mac, the Dock's count and the paired devices' switches.

@MainActor @Test func notificationKindsAreOnUntilTurnedOffAndTellTheBackendTheAgentsTwo() {
    let defaults = TestDefaults.store("notify-kinds")
    var kinds = NotificationKinds(defaults)
    #expect(NotificationKinds.Kind.allCases.allSatisfy { kinds[$0] }, "every kind starts on")
    #expect(kinds.config == ["notify_agent_done": "true", "notify_agent_asks": "true"])
    let shell = ShellStore(preferences: defaults)
    shell.setNotify(.agentDone, false)
    shell.setNotify(.dockBadge, false)
    kinds = NotificationKinds(defaults)
    #expect(!kinds.agentDone && kinds.agentAsks && kinds.reviews && !kinds.dockBadge, "kept for the next launch")
    #expect(kinds.config == ["notify_agent_done": "false", "notify_agent_asks": "true"])
    #expect(ShellStore(preferences: defaults).notifyKinds == kinds)
}

@MainActor @Test func agentNewsIsToldOnceForASessionAlreadyListed() {
    var tracker = AgentNewsTracker()
    func state(busy: Bool = false, asks: Bool = false, done: Bool = false, turn: String? = nil) -> RemoteSessionStatus {
        RemoteSessionStatus(live: true, busy: busy, needsInput: asks, done: done, completionID: turn)
    }
    // A session first seen with news is new to the app, not news.
    #expect(tracker.consume(["a": state(busy: true), "b": state(asks: true)]).isEmpty)
    let asked = tracker.consume(["a": state(busy: true, asks: true), "b": state(asks: true)])
    #expect(asked.map(\.id) == ["a"] && asked.first?.news == .asks)
    #expect(tracker.consume(["a": state(busy: true, asks: true), "b": state(asks: true)]).isEmpty, "told once")
    let finished = tracker.consume(["a": state(done: true, turn: "t1"), "b": state()])
    #expect(finished.map(\.id) == ["a"] && finished.first?.news == .finished("t1"))
    // Seen on the Mac as it ended: no news.
    #expect(tracker.consume(["a": state(done: false, turn: "t2"), "b": state()]).isEmpty)
    #expect(tracker.consume(["a": state(done: true, turn: "t3"), "b": state()]).first?.news == .finished("t3"))
    #expect(AgentNewsTracker.waiting(["a": state(done: true, turn: "t3"), "b": state(asks: true), "c": state(busy: true)]) == 2,
            "the Dock counts the ones waiting on someone")
}

@MainActor @Test func anAgentsNoticeIsNotShownForTheSessionOnScreen() async {
    let store = NotificationStore(), recorder = RecordingNotifications()
    store.configure(recorder)
    var shown: String?
    store.isShowingSession = { $0 == shown }
    let notice = NativeNotice(kind: .agent, title: "Fix the build", body: "Claude finished", task: "s1")
    shown = "s1"
    store.receiveAgent(notice)
    await store.waitForDelivery()
    #expect(recorder.notices.isEmpty && !store.shouldPresentBanner(for: notice))
    shown = "s2"
    store.receiveAgent(notice)
    await store.waitForDelivery()
    #expect(recorder.notices.map(\.task) == ["s1"] && store.shouldPresentBanner(for: notice))
    store.retire()
}

@MainActor @Test func settingsTurnsAPairedDevicesPushOnAndOff() async throws {
    let remote = FakeRemote()
    remote.set(invitations: [], clients: [RemoteClient(id: "phone", label: "iPhone", createdAt: "2026-12-30T12:00:00Z", notified: true)])
    let model = RemoteSettingsViewModel(makeBrowser: { nil }, name: { "This Mac" })
    model.connect(remote)
    model.setListsDevices(true)
    for _ in 0..<300 where model.clients.first?.notified != true { try await Task.sleep(for: .milliseconds(10)) }
    #expect(model.clients.first?.notified == true, "read without the Remote section's Bonjour")
    await model.setNotified(model.clients[0], false)
    #expect(remote.calls.contains("notify phone false") && model.clients.first?.notified == false && model.notifying.isEmpty)
    #expect(!remote.calls.contains { $0.hasPrefix("connect") }, "the device list looks for no Mac")
    model.retire()
}
