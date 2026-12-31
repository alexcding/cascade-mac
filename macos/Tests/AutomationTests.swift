import Foundation
import Testing

private actor AutomationFixture: AutomationService {
    var automations: [Automation]
    let catalogValue: AutomationCatalog
    var settingsValue = AutomationSettings(paused: false, forwardWebhooks: false, forwarding: [], forwardable: [])
    var saveCalls: [Automation] = []
    var deleteCalls: [String] = []
    var dryRunCalls: [Automation] = []
    var runCalls: [String] = []
    var stopCalls: [String] = []
    var worker: AutomationTrace?
    private var nextID = 1

    init(automations: [Automation], catalog: AutomationCatalog) {
        self.automations = automations
        self.catalogValue = catalog
    }

    func list() async throws -> [Automation] { automations }
    func catalog() async throws -> AutomationCatalog { catalogValue }
    /// A held save stays in flight until `release()`, so a test can act while it is out.
    private var holding = false
    private var held: CheckedContinuation<Void, Never>?
    func hold() { holding = true }
    func release() { holding = false; held?.resume(); held = nil }
    func save(_ automation: Automation) async throws -> Automation {
        saveCalls.append(automation)
        if holding { await withCheckedContinuation { held = $0 } }
        var stored = automation
        if stored.id.isEmpty { stored.id = "saved-\(nextID)"; nextID += 1 }
        if let index = automations.firstIndex(where: { $0.id == stored.id }) { automations[index] = stored }
        else { automations.append(stored) }
        return stored
    }
    func delete(id: String) async throws {
        deleteCalls.append(id)
        automations.removeAll { $0.id == id }
    }
    func samples(kind: String, projects: [String], jql: String) async throws -> [AutomationSample] { [] }
    func dryRun(_ automation: Automation, sample: AutomationSample, event: String?) async throws -> AutomationTrace {
        dryRunCalls.append(automation)
        return AutomationTrace(automationId: automation.id, automationName: automation.name, eventKind: "pr",
                               eventKey: sample.id, subject: sample.label, mode: "dry", triggerMatched: true,
                               triggerDetail: "matched", status: "completed", steps: [], startedAt: "t0", finishedAt: "t1")
    }
    func runScheduled(id: String, timeout: TimeInterval) async throws -> AutomationTrace {
        runCalls.append(id)
        if automations.first(where: { $0.id == id })?.isProjectRun == true {
            let run = manualRun(id, "running")
            worker = run
            return run
        }
        return manualRun(id, "completed")
    }
    func stopRun(id: String, key: String) async throws {
        stopCalls.append(id + "/" + key)
        if worker?.automationId == id, worker?.eventKey == key { worker = manualRun(id, "cancelled") }
    }
    private func manualRun(_ id: String, _ status: String) -> AutomationTrace {
        AutomationTrace(automationId: id, automationName: "", eventKind: "manual", eventKey: "manual:1",
                               subject: "", mode: "live", triggerMatched: true, triggerDetail: "run by hand",
                               status: status, steps: [], startedAt: "t0", finishedAt: "t1")
    }
    func run(id: String, sample: AutomationSample, event: String?) async throws -> AutomationTrace {
        runCalls.append(id)
        return AutomationTrace(automationId: id, automationName: "", eventKind: "pr", eventKey: sample.id,
                               subject: sample.label, mode: "live", triggerMatched: true, triggerDetail: "matched",
                               status: "completed", steps: [], startedAt: "t0", finishedAt: "t1")
    }
    func runs(id: String?) async throws -> [AutomationTrace] { [worker].compactMap { $0 } }
    func settings() async throws -> AutomationSettings { settingsValue }
    var fixedForwarders: [String] = []
    func fixForwarder(repo: String) async throws { fixedForwarders.append(repo) }
    func setSettings(_ value: AutomationSettings) { settingsValue = value }
    var settingsUpdates = 0
    func updateSettings(paused: Bool?, forwardWebhooks: Bool?) async throws -> AutomationSettings {
        settingsUpdates += 1
        if let paused { settingsValue.paused = paused }
        if let forwardWebhooks { settingsValue.forwardWebhooks = forwardWebhooks }
        return settingsValue
    }
}

private func fixtureCatalog() -> AutomationCatalog {
    let openedTrigger = AutomationCatalog.Node(kind: "trigger", type: "pr.opened", group: "PR", label: "PR opened",
                                               summary: "Fires when a PR opens", subject: "pr", params: [])
    let authorParam = AutomationCatalog.Param(key: "users", label: "Authors", kind: "list", options: nil,
                                              placeholder: nil, help: nil, default: .list(["octocat"]))
    let authorFilter = AutomationCatalog.Node(kind: "filter", type: "pr.author", group: "PR", label: "Author is",
                                              summary: "Matches the PR author", subject: "pr", params: [authorParam])
    let bodyParam = AutomationCatalog.Param(key: "body", label: "Comment", kind: "template", options: nil,
                                            placeholder: nil, help: nil, default: .text("LGTM"))
    let approveAction = AutomationCatalog.Node(kind: "action", type: "github.approve", group: "GitHub",
                                               label: "Approve PR", summary: "Approves the pull request", subject: "pr",
                                               params: [bodyParam])
    let template = AutomationCatalog.Template(id: "tpl-1", name: "Auto approve", summary: "Approves trusted authors",
                                              automation: Automation(name: "Auto approve", mode: .off,
                                                                     trigger: .init(types: ["pr.opened"])))
    return AutomationCatalog(triggers: [openedTrigger], filters: [authorFilter], actions: [approveAction],
                             templates: [template], variables: [])
}

private func fixtureAutomation(id: String, name: String) -> Automation {
    var automation = Automation(name: name, mode: .live, trigger: .init(types: ["pr.opened"]))
    automation.id = id
    return automation
}

@MainActor private func connectedAutomation(_ service: AutomationFixture) async -> AutomationViewModel {
    let model = AutomationViewModel()
    model.setVisible(true)
    model.connect(service)
    while model.loading { await Task.yield() }
    return model
}

/// An empty list is shown as empty each time the page is come back to, never behind the spinner again: that flickered the page.
@MainActor @Test func comingBackToAnEmptyListShowsNoSpinner() async throws {
    let service = AutomationFixture(automations: [], catalog: fixtureCatalog())
    let model = await connectedAutomation(service)
    #expect(model.automations.isEmpty && !model.loading)
    model.setVisible(false)
    model.setVisible(true)
    #expect(!model.loading, "read again behind what is shown")
    model.refresh()
    #expect(!model.loading)
}

@MainActor @Test func automationConnectLoadsListCatalogAndSettingsAndOpensNothing() async throws {
    let service = AutomationFixture(automations: [fixtureAutomation(id: "a1", name: "First"),
                                                  fixtureAutomation(id: "a2", name: "Second")],
                                    catalog: fixtureCatalog())
    let model = await connectedAutomation(service)
    #expect(model.automations.map(\.id) == ["a1", "a2"])
    #expect(model.catalog != nil && model.settings != nil)
    #expect(model.draft == nil, "the table shows until a row is opened")
    model.select("a1")
    #expect(model.draft?.id == "a1" && model.baseline?.id == "a1")
    await model.stop()
}

@MainActor @Test func automationCloseGoesBackToTheTableAndKeepsUnsavedWork() async throws {
    let service = AutomationFixture(automations: [fixtureAutomation(id: "a1", name: "First")], catalog: fixtureCatalog())
    let model = await connectedAutomation(service)
    model.select("a1")
    model.draft?.name = "First, edited"
    model.close()
    #expect(model.draft == nil && model.openKey == nil && model.hasUnsavedEdits("a1"))
    model.create(from: nil)
    let newKey = try #require(model.openKey)
    model.close()
    #expect(model.newDrafts.map(\.key) == [newKey])
    model.discard(newKey)
    #expect(model.newDrafts.isEmpty)
    model.select("a1")
    #expect(model.draft?.name == "First, edited" && model.dirty)
    await model.stop()
}

@MainActor @Test func automationRowSwitchesModeAndDeletesWithoutOpening() async throws {
    let service = AutomationFixture(automations: [fixtureAutomation(id: "a1", name: "First"), fixtureAutomation(id: "a2", name: "Second")],
                                    catalog: fixtureCatalog())
    let model = await connectedAutomation(service)
    // Edits set aside on a1 stay unsaved, and take the mode the row switched to.
    model.select("a1"); model.draft?.name = "First, edited"; model.close()
    await model.setMode(.off, of: "a1")
    #expect(await service.saveCalls.map(\.name) == ["First"])
    #expect(model.automations.first { $0.id == "a1" }?.mode == .off && model.draft == nil)
    model.select("a1")
    #expect(model.draft?.mode == .off && model.draft?.name == "First, edited")
    model.close()
    await model.delete(id: "a2")
    #expect(await service.deleteCalls == ["a2"] && model.automations.map(\.id) == ["a1"] && model.draft == nil)
    await model.stop()
}

@MainActor @Test func automationEditingTheDraftNameMarksDirtyAndRevertRestoresBaseline() async throws {
    let service = AutomationFixture(automations: [fixtureAutomation(id: "a1", name: "First")], catalog: fixtureCatalog())
    let model = await connectedAutomation(service)
    model.select("a1")
    let baseline = try #require(model.baseline)
    var edited = try #require(model.draft)
    edited.name = "Renamed"
    model.draft = edited
    #expect(model.dirty)
    model.revert()
    #expect(model.draft == baseline && !model.dirty)
    await model.stop()
}

@MainActor @Test func automationCreateFromTemplateYieldsAnUnsavedDraftAndSaveStoresIt() async throws {
    let service = AutomationFixture(automations: [], catalog: fixtureCatalog())
    let model = await connectedAutomation(service)
    var received: [AutomationViewModel.Action] = []
    model.onAction = { received.append($0) }
    let template = try #require(model.catalog?.templates.first)
    model.create(from: template)
    #expect(model.draft?.id == "" && model.draft?.mode == .off && model.canSave)
    await model.save()
    #expect(await service.saveCalls.count == 1)
    #expect(model.draft?.id.isEmpty == false && !model.dirty)
    #expect(received == [.saved(try #require(model.draft))])
    await model.stop()
}

@MainActor @Test func automationAddRemoveAndMoveStepsUseCatalogueDefaultsAndReorderWithinKind() async throws {
    let service = AutomationFixture(automations: [], catalog: fixtureCatalog())
    let model = await connectedAutomation(service)
    model.create(from: nil)
    model.addStep(.filter, type: "pr.author")
    model.addStep(.filter, type: "pr.author")
    let steps = try #require(model.draft?.steps)
    #expect(steps.count == 2 && steps.allSatisfy { $0.kind == .filter && $0.type == "pr.author" })
    #expect(steps[0].params["users"] == .list(["octocat"]))
    let firstID = steps[0].id, secondID = steps[1].id
    model.moveStep(firstID, by: 1)
    #expect(model.draft?.steps.map(\.id) == [secondID, firstID])
    model.removeStep(secondID)
    #expect(model.draft?.steps.map(\.id) == [firstID])
    await model.stop()
}

@MainActor @Test func automationDryRunSendsTheUnsavedDraftAndNeverCallsRun() async throws {
    let service = AutomationFixture(automations: [], catalog: fixtureCatalog())
    let model = await connectedAutomation(service)
    model.create(from: nil)
    model.sample = AutomationSample(id: "s1", kind: "pr", projectId: nil, number: 1, key: nil, label: "PR #1")
    await model.dryRun()
    #expect(await service.dryRunCalls.count == 1)
    #expect(await service.dryRunCalls.first?.id == "")
    #expect(await service.runCalls.isEmpty)
    #expect(model.trace != nil)
    await model.stop()
}

@MainActor @Test func automationRetiredModelIgnoresEveryEntryPoint() async throws {
    let service = AutomationFixture(automations: [fixtureAutomation(id: "a1", name: "First")], catalog: fixtureCatalog())
    let model = await connectedAutomation(service)
    let draftBefore = model.draft
    model.retire()
    let saveCallsBefore = await service.saveCalls.count
    let dryRunCallsBefore = await service.dryRunCalls.count
    model.select("a1")
    model.create(from: nil)
    model.addStep(.filter, type: "pr.author")
    await model.save()
    model.sample = AutomationSample(id: "s1", kind: "pr", projectId: nil, number: 1, key: nil, label: "PR #1")
    await model.dryRun()
    #expect(model.draft == draftBefore)
    #expect(await service.saveCalls.count == saveCallsBefore)
    #expect(await service.dryRunCalls.count == dryRunCallsBefore)
    #expect(model.retired)
}

@MainActor @Test func automationCoordinatorPresentsOnlyWhenAutomationIsTheCurrentSelection() async throws {
    let service = AutomationFixture(automations: [fixtureAutomation(id: "a1", name: "First")], catalog: fixtureCatalog())
    let root = AppCoordinator(factory: NativeCreationFlowFactory(chooseFolder: { nil }))
    root.navigate(to: .automation)
    let model = root.makeAutomation(factory: NativeAutomationFeatureFactory())
    model.connect(service)
    #expect(root.automationCoordinator?.model === model)
    #expect(root.automationCoordinator?.canPresent() == true)
    root.navigate(to: .overview)
    #expect(root.automationCoordinator?.canPresent() == false)
    root.automationCoordinator?.retire()
    await model.stop()
}

@MainActor @Test func webhookForwardingRowReadsWritesAndStopsWhenRetired() async throws {
    let service = AutomationFixture(automations: [], catalog: fixtureCatalog())
    let model = WebhookForwardingViewModel()
    // Unknown until read, it shows the default: on.
    #expect(model.enabled && model.status == nil)
    model.connect(service)
    model.refresh()
    for _ in 0..<200 where model.settings == nil { try await Task.sleep(for: .milliseconds(5)) }
    #expect(model.settings != nil && !model.enabled)
    #expect(model.status == "Webhook forwarding is off. Pull requests refresh when you look at them.")
    await model.setEnabled(true)
    #expect(model.enabled && !model.saving)
    // On, but the extension the forwarders run is missing: the card says to install it.
    #expect(model.status(extensionInstalled: false)?.hasPrefix("Install the gh webhook extension") == true)
    #expect(model.status(extensionInstalled: true)?.hasPrefix("Install") == false)
    #expect(await service.settingsUpdates == 1)
    model.retire()
    await model.setEnabled(false)
    #expect(await service.settingsUpdates == 1 && model.enabled)
}

@MainActor @Test func webhookForwardingListsProjectsAndFixesABlockedOne() async throws {
    let service = AutomationFixture(automations: [], catalog: fixtureCatalog())
    let blocked = ForwardingProject(id: "p1", name: "Record", repo: "o/record", state: .hookExists, error: "Hook already exists")
    let running = ForwardingProject(id: "p2", name: "Cascade", repo: "o/cascade", state: .running)
    await service.setSettings(AutomationSettings(paused: false, forwardWebhooks: true, forwarding: ["o/cascade"],
                                                 forwardable: ["o/cascade", "o/record"], projects: [blocked, running]))
    let model = WebhookForwardingViewModel()
    model.connect(service)
    model.refresh()
    for _ in 0..<200 where model.settings == nil { try await Task.sleep(for: .milliseconds(5)) }
    #expect(model.projects.map(\.repo) == ["o/record", "o/cascade"])
    #expect(WebhookForwardingViewModel.detail(blocked).label == "Blocked")
    #expect(WebhookForwardingViewModel.detail(running).tone == .success)
    #expect(model.status == "Repositories forwarding events: 1 of 2. The rest refresh when you look at them.")
    let fixing = Task { await model.fix("o/record") }
    for _ in 0..<200 where await service.fixedForwarders.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
    #expect(await service.fixedForwarders == ["o/record"])
    #expect(model.fixing == nil && model.error == nil)
    // Retired, a fix is refused, and the pending refresh after the last one never lands.
    model.retire()
    fixing.cancel()
    await model.fix("o/record")
    #expect(await service.fixedForwarders == ["o/record"])
}

@MainActor @Test func webhookForwardingSaysWhenEveryProjectTurnedItOff() async throws {
    let service = AutomationFixture(automations: [], catalog: fixtureCatalog())
    let off = ForwardingProject(id: "p1", name: "Record", repo: "o/record", state: .disabled)
    await service.setSettings(AutomationSettings(paused: false, forwardWebhooks: true, forwarding: [], forwardable: [], projects: [off]))
    let model = WebhookForwardingViewModel()
    model.connect(service)
    model.refresh()
    for _ in 0..<200 where model.settings == nil { try await Task.sleep(for: .milliseconds(5)) }
    #expect(model.status == "Every project has forwarding turned off in its settings.")
}

@MainActor @Test func automationUnsavedWorkSurvivesOpeningAnotherPipeline() async throws {
    let service = AutomationFixture(automations: [fixtureAutomation(id: "a1", name: "First"), fixtureAutomation(id: "a2", name: "Second")],
                                    catalog: fixtureCatalog())
    let model = await connectedAutomation(service)
    // A new pipeline, named, then a saved one opened: the new one stays listed and comes back as typed.
    model.create(from: nil)
    model.draft?.name = "Not saved yet"
    let newKey = try #require(model.openKey)
    model.select("a1")
    #expect(model.draft?.id == "a1" && !model.dirty)
    #expect(model.newDrafts.map(\.draft.name) == ["Not saved yet"])
    // An edit to a saved pipeline is set aside the same way, and marked in the list.
    model.draft?.name = "First, edited"
    model.select("a2")
    #expect(model.hasUnsavedEdits("a1") && !model.hasUnsavedEdits("a2"))
    model.select(newKey)
    #expect(model.isNew && model.draft?.name == "Not saved yet")
    model.select("a1")
    #expect(model.draft?.name == "First, edited" && model.dirty)
    model.revert()
    #expect(!model.hasUnsavedEdits("a1") && model.draft?.name == "First")
    // Saving the new one takes it out of the unsaved rows; discarding one opens the next row.
    model.select(newKey)
    await model.save()
    #expect(model.newDrafts.isEmpty && model.openKey == model.draft?.id && model.automations.count == 3)
    model.create(from: nil)
    model.revert()
    #expect(model.newDrafts.isEmpty && model.draft == nil)
    #expect(await service.saveCalls.count == 1)
    await model.stop()
}

@MainActor private func whileSaving(_ model: AutomationViewModel, _ service: AutomationFixture,
                                   _ act: () -> Void) async throws {
    await service.hold()
    let saving = Task { await model.save() }
    let deadline = ContinuousClock.now + .seconds(5)
    while await service.saveCalls.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
    act()
    await service.release()
    await saving.value
}

@MainActor @Test func automationSaveLandingOnAnotherRowLeavesThatRowAndNoDuplicate() async throws {
    let service = AutomationFixture(automations: [fixtureAutomation(id: "b", name: "B")], catalog: fixtureCatalog())
    let model = await connectedAutomation(service)
    model.create(from: nil)
    model.draft?.name = "X"
    // The reply comes back after the user has moved to B.
    try await whileSaving(model, service) { model.select("b") }
    #expect(model.selectedID == "b" && model.draft?.name == "B" && !model.dirty)
    #expect(model.newDrafts.isEmpty, "the saved pipeline must not stay behind as an unsaved row")
    #expect(model.automations.map(\.name).sorted() == ["B", "X"])
    #expect(await service.saveCalls.count == 1)
    await model.stop()
}

@MainActor @Test func automationSaveKeepsWhatWasTypedWhileItWasOut() async throws {
    let service = AutomationFixture(automations: [fixtureAutomation(id: "a", name: "First")], catalog: fixtureCatalog())
    let model = await connectedAutomation(service)
    model.select("a")
    model.draft?.name = "Second"
    try await whileSaving(model, service) { model.draft?.name = "Third" }
    #expect(model.draft?.name == "Third" && model.baseline?.name == "Second")
    #expect(model.dirty && !model.saved, "the later typing is still to be saved")
    await model.stop()
}

@MainActor @Test func automationCanStopManualWorkerAfterReopeningDisabledSchedule() async throws {
    let service = AutomationFixture(automations: [], catalog: fixtureCatalog())
    let model = await connectedAutomation(service)
    model.updateProjects([Project(id: "p1", name: "Apollo", repo: "o/apollo", color: nil, workspace: "/tmp/apollo")])
    model.create(.project)
    model.draft?.schedule.prompt = "Audit"
    model.draft?.schedule.testCommand = "cargo test"
    await model.save()
    let id = try #require(model.selectedID)
    await model.runScheduled()
    #expect(model.activeWorker?.eventKey == "manual:1")
    await model.runScheduled()
    #expect(await service.runCalls == [id])
    model.close()
    model.select(id)
    while model.runsLoading { await Task.yield() }
    #expect(model.activeWorker?.eventKey == "manual:1")
    await model.stopRun()
    let deadline = ContinuousClock.now + .seconds(2)
    while model.activeWorker != nil && ContinuousClock.now < deadline { await Task.yield() }
    #expect(model.activeWorker == nil)
    #expect(model.trace?.status == "cancelled")
    #expect(await service.stopCalls == [id + "/manual:1"])
    #expect(model.draft?.mode == .off)
    #expect(await service.saveCalls.count == 1)
    await model.stop()
}

@MainActor @Test func automationFollowsProjectRunUntilSettledAfterEditingCommand() async throws {
    for reopen in [false, true] {
        let service = AutomationFixture(automations: [], catalog: fixtureCatalog())
        let model = await connectedAutomation(service)
        model.updateProjects([Project(id: "p1", name: "Apollo", repo: "o/apollo", color: nil, workspace: "/tmp/apollo")])
        model.create(.project)
        model.draft?.schedule.prompt = "Audit"
        model.draft?.schedule.testCommand = "cargo test"
        await model.save()
        let id = try #require(model.selectedID)
        await model.runScheduled()
        if reopen {
            model.close()
            model.select(id)
        }
        while model.runsLoading { await Task.yield() }
        let worker = try #require(model.activeWorker)
        model.draft?.schedule.testCommand = "swift test"
        await model.save()
        #expect(model.baseline?.schedule.testCommand == "swift test")
        // Simulate the backend settling after the save response.
        try await service.stopRun(id: id, key: worker.eventKey)
        model.receive(scope: "runs")
        let deadline = ContinuousClock.now + .seconds(5)
        while model.activeWorker != nil && ContinuousClock.now < deadline { await Task.yield() }
        #expect(model.activeWorker == nil)
        #expect(model.runs.first?.status == "cancelled")
        await model.runScheduled()
        #expect(model.trace?.status == "running")
        await model.stop()
    }
}

@MainActor @Test func automationScheduledCreateFillsProjectAndAgentAndRunsNow() async throws {
    let service = AutomationFixture(automations: [fixtureAutomation(id: "a1", name: "Event")], catalog: fixtureCatalog())
    let model = await connectedAutomation(service)
    model.updateProjects([Project(id: "p1", name: "Apollo", repo: "o/apollo", color: nil, workspace: "/tmp/apollo")])
    model.create(.schedule)
    let draft = try #require(model.draft)
    #expect(draft.kind == .schedule && draft.schedule.project == "p1" && draft.schedule.cli == SessionAgent.primary.rawValue)
    #expect(draft.summary(nil) == draft.schedule.summary)
    // Run Now needs a saved automation with nothing unsaved.
    model.draft?.schedule.prompt = "Audit"
    await model.runScheduled()
    #expect(await service.runCalls.isEmpty)
    await model.save()
    await model.runScheduled()
    #expect(await service.runCalls.count == 1 && model.trace?.status == "completed")
    // The table's sections: the scheduled one first, then the event one under its trigger's group.
    model.close()
    #expect(model.sections.first?.id == AutomationSection.scheduled)
    #expect(model.sections.first?.rows.map(\.automation.kind) == [.schedule])
    #expect(model.sections.last?.rows.map(\.key) == ["a1"])
    // The tabs go by mode: the saved schedule starts Off, as the fixture's event one is.
    let modes = Dictionary(uniqueKeysWithValues: model.automations.map { ($0.id, $0.mode) })
    model.stateFilter = .enabled
    #expect(Set(model.shownAutomations.map(\.id)) == Set(modes.filter { $0.value == .live }.keys))
    model.stateFilter = .off
    #expect(Set(model.shownAutomations.map(\.id)) == Set(modes.filter { $0.value == .off }.keys))
    model.stateFilter = .all
    #expect(model.shownAutomations.count == model.automations.count)
    await model.stop()
}

@Test func automationScheduleDecodesWithDefaultsAndReadsAsItRuns() throws {
    let decoded = try JSONDecoder().decode(Automation.self, from: Data(#"{"id":"s","kind":"schedule","schedule":{"prompt":"p","repeat":"hours","everyHours":4,"time":"09:15"}}"#.utf8))
    #expect(decoded.kind == .schedule && decoded.schedule.everyHours == 4 && decoded.schedule.graceMinutes == 720)
    #expect(decoded.schedule.workspace == .new && decoded.schedule.session == .fresh)
    let legacy = try JSONDecoder().decode(Automation.self, from: Data(#"{"id":"e","name":"Old"}"#.utf8))
    #expect(legacy.kind == .event, "a pipeline saved before kinds existed is an event one")
    var weekly = Automation.Schedule()
    weekly.repeat = .weekly; weekly.days = [1, 3]; weekly.time = "18:30"
    let names = Calendar.current.shortWeekdaySymbols
    #expect(weekly.summary.hasPrefix("\(names[1]), \(names[3]) at "))
    weekly.hour = 7; weekly.minute = 5
    #expect(weekly.time == "07:05")
    var unpadded = Automation.Schedule(); unpadded.time = "9:5"
    #expect(unpadded.hour == 9 && unpadded.minute == 5)
    unpadded.minute = 30
    #expect(unpadded.time == "09:30", "written back as HH:MM")
    var cron = Automation.Schedule()
    cron.repeat = .cron; cron.cron = "0 9 * * 1-5"
    #expect(cron.summary.contains("0 9 * * 1-5"))
}

// The table's sections: by category in the catalogue's order, an unknown trigger under Other; a new
// automation in its section under its mode's tab, which the table moves to, while the search matches it.
@MainActor @Test func automationSectionsGroupByCategoryAndKeepNewOnesInSearch() async throws {
    var unknown = Automation(name: "Mystery", mode: .off, trigger: .init(types: ["nobody.knows"]))
    unknown.id = "u1"
    let service = AutomationFixture(automations: [unknown, fixtureAutomation(id: "a1", name: "Approve")], catalog: fixtureCatalog())
    let model = await connectedAutomation(service)
    #expect(model.sections.map(\.id) == ["PR", AutomationSection.other])
    #expect(model.sections.first?.title == "PR" && model.sections.last?.title == "Other")
    // Made from a template on the On tab, it starts Off: the table moves to Off, where it sits last
    // in its section, and the On tab leaves it out.
    model.stateFilter = .enabled
    model.create(from: try #require(model.catalog?.templates.first))
    model.close()
    #expect(model.stateFilter == .off)
    let pr = try #require(model.sections.first { $0.id == "PR" })
    #expect(pr.rows.map(\.automation.name) == ["Auto approve"] && pr.rows.last?.isNew == true)
    #expect(model.sections.contains { $0.id == AutomationSection.other }, "the saved Off one is on the Off tab")
    model.stateFilter = .enabled
    #expect(model.sections.flatMap(\.rows).map(\.automation.name) == ["Approve"])
    model.stateFilter = .off
    // A search that matches nothing leaves no section, the new one included.
    model.query = "zzz"
    #expect(model.sections.isEmpty)
    model.query = "auto"
    #expect(model.sections.flatMap(\.rows).map(\.isNew) == [true])
    await model.stop()
}

// A row switched on from the Off tab takes the table to the On tab, so it never vanishes.
@MainActor @Test func automationSwitchedRowTakesTheTableToItsTab() async throws {
    var off = Automation(name: "Quiet", mode: .off, trigger: .init(types: ["pr.opened"]))
    off.id = "q1"
    let model = await connectedAutomation(AutomationFixture(automations: [off], catalog: fixtureCatalog()))
    model.stateFilter = .off
    await model.setMode(.live, of: "q1")
    #expect(model.stateFilter == .enabled && model.shownAutomations.map(\.id) == ["q1"])
    model.stateFilter = .all
    await model.setMode(.off, of: "q1")
    #expect(model.stateFilter == .all, "All shows every mode, so it stays")
    await model.stop()
}

// With no automations, the templates in the table's categories, narrowed by the search.
@MainActor @Test func automationTemplateSectionsFollowTheSearch() async throws {
    let model = await connectedAutomation(AutomationFixture(automations: [], catalog: fixtureCatalog()))
    #expect(model.templateSections.map(\.id) == ["PR"])
    #expect(model.templateSections.first?.templates.map(\.id) == ["tpl-1"])
    model.query = "trusted"
    #expect(model.templateSections.first?.templates.map(\.id) == ["tpl-1"], "the summary is searched too")
    model.query = "nothing like it"
    #expect(model.templateSections.isEmpty)
    await model.stop()
}

@MainActor @Test func automationProjectRunsRequireTestsAndKeepTheirOwnWorktrees() async throws {
    let service = AutomationFixture(automations: [], catalog: fixtureCatalog())
    let model = await connectedAutomation(service)
    model.updateProjects([Project(id: "p1", name: "Apollo", repo: "o/apollo", color: nil, workspace: "/tmp/apollo")])
    model.create(.project)
    model.draft?.schedule.prompt = "Check the retry logic"
    let draft = try #require(model.draft)
    #expect(draft.isProjectRun && draft.mode == .off)
    #expect(draft.schedule.workspace == .new && draft.schedule.session == .fresh)
    #expect(draft.schedule.project == "p1" && draft.schedule.cli == SessionAgent.primary.rawValue)
    #expect(!model.canSave)
    model.draft?.schedule.testCommand = "   "
    await model.save()
    #expect(await service.saveCalls.isEmpty)
    model.draft?.schedule.testCommand = "swift test"
    #expect(model.canSave)
    await model.save()
    let saved = try #require(model.baseline)
    let data = try JSONEncoder().encode(saved)
    let restored = try JSONDecoder().decode(Automation.self, from: data)
    #expect(restored == saved)
    #expect(restored.isProjectRun && restored.schedule.testCommand == "swift test")
    model.draft?.schedule.testCommand = ""
    #expect(!model.canSave && model.draft?.isProjectRun == true)
    await model.stop()
}

@MainActor @Test func automationEditingAnExistingTerminalSchedulePreservesWorktreeAndSession() async throws {
    let data = Data(#"{"id":"old","kind":"schedule","schedule":{"workspace":"worktree","branch":"feature","session":"reuse"}}"#.utf8)
    let saved = try JSONDecoder().decode(Automation.self, from: data)
    let service = AutomationFixture(automations: [saved], catalog: fixtureCatalog())
    let model = await connectedAutomation(service)
    model.select(saved.id)
    model.draft?.name = "Review existing changes"
    await model.save()
    let edited = try #require(model.baseline)
    #expect(!edited.isProjectRun && edited.schedule == saved.schedule)
    #expect(edited.schedule.workspace == .worktree && edited.schedule.session == .reuse)
    let encoded = try JSONEncoder().encode(edited.schedule)
    let wire = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    #expect(wire["acpCheck"] == nil)
    await model.stop()
}
