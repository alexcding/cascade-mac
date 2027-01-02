import AppKit
import Foundation
import Testing

private actor ProjectFixture: ProjectService {
    var project = Project(id: "p", name: "Native", repo: "o/r", color: nil, workspace: "/tmp/repo")
    var fails = false
    var deleted: [String] = []
    func fail(_ value: Bool) { fails = value }
    func load(_ id: String) -> Project { project }
    func save(_ draft: ProjectDraft, id: String?) throws -> Project {
        if fails { throw BackendError.operation("Save unavailable") }
        project = Project(id: id ?? "created", name: draft.name, repo: draft.repo, color: nil,
                          workspace: draft.workspace, ide: draft.ide, ideTarget: draft.ideTarget,
                          jiraProjectKey: draft.jiraProjectKey, ideCmd: draft.ideCmd)
        return project
    }
    func delete(_ id: String) throws {
        if fails { throw BackendError.operation("Delete unavailable") }
        deleted.append(id)
    }
    func detectRepository(_ path: String) -> String { path.hasSuffix("/bare") ? "" : "detected/repo" }
}

@MainActor @Test func projectEditorRetainsEditsOnRefreshAndFailureAndDeletesOnlyAfterConfirmation() async throws {
    let service = ProjectFixture()
    let initial = await service.load("p")
    var saved: Project?
    var removed: String?
    var deletion: ProjectEditorViewModel.DeletionRequest?
    let editor = ProjectEditorViewModel(project: initial, service: service, chooseFolder: { "/tmp/picked" })
    editor.onAction = { action in
        switch action {
        case .saved(let value): saved = value
        case .deleted(let id): removed = id
        case .requestDeletion(let request): deletion = request
        }
    }
    await editor.pickFolder()
    await editor.detectRepository()
    #expect(editor.draft.workspace == "/tmp/picked" && editor.draft.repo == "detected/repo")
    editor.draft.name = "Unsaved name"
    editor.update(initial)
    #expect(editor.draft.name == "Unsaved name" && editor.dirty)
    await service.fail(true)
    await editor.save()
    #expect(saved == nil && editor.error == "Save unavailable" && editor.dirty)
    await service.fail(false)
    await editor.save()
    #expect(saved?.name == "Unsaved name" && !editor.dirty && editor.saved)
    editor.requestDeletion()
    #expect(await service.deleted.isEmpty)
    let request = try #require(deletion)
    await service.fail(true)
    await editor.delete(request)
    #expect(removed == nil && editor.error == "Delete unavailable")
    await service.fail(false)
    await editor.delete(request)
    #expect(removed == "p")
}

@Test func projectDraftValidatesPathsWithoutSerializingAutomationOrRunDestinations() throws {
    var draft = ProjectDraft()
    #expect(draft.validationError != nil)
    draft.name = "Native"; draft.workspace = "relative/path"
    #expect(draft.validationError != nil)
    draft.workspace = "/tmp/repo"; draft.ideTarget = "../another/App.xcodeproj"
    #expect(draft.validationError != nil)
    draft.ideTarget = "App/App.xcworkspace"
    #expect(draft.validationError == nil)
    let body = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(draft)) as? [String: Any])
    #expect(body["runScheme"] == nil)
    // Forwarding is the project's own switch, since it puts a webhook on the repo: on unless turned off.
    #expect(body["forwardWebhooks"] as? Bool == true)
    #expect(!ProjectDraft(Project(id: "p", name: "P", repo: "o/r", color: nil, workspace: "/tmp", forwardWebhooks: false)).forwardWebhooks)
    // The worktree fields are the project's own and save with it, text kept as typed.
    draft.worktreeSetup = "npm ci\n"; draft.worktreeInclude = ".env\n!.env.example"
    let saved = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(draft)) as? [String: Any])
    #expect(saved["worktreeSetup"] as? String == "npm ci\n" && saved["worktreeInclude"] as? String == ".env\n!.env.example")
    #expect(ProjectDraft(Project(id: "p", name: "P", repo: "", color: nil, workspace: "/tmp/repo", worktreeSetup: "make", worktreeInclude: ".env")).worktreeSetup == "make")
}

@MainActor @Test func newProjectChooseDetectsTheRepositoryAndCancelledPickKeepsTheDraft() async {
    let picked = ProjectEditorViewModel(project: nil, service: ProjectFixture(), chooseFolder: { "/tmp/picked" })
    await picked.chooseWorkspace()
    #expect(picked.draft.workspace == "/tmp/picked" && picked.draft.repo == "detected/repo" && !picked.busy)
    #expect(picked.draft.name == "repo")
    picked.draft.workspace = "/tmp/bare"
    await picked.detectRepository()
    #expect(picked.draft.repo.isEmpty && picked.draft.name == "bare")
    picked.draft.name = "Typed"
    await picked.detectRepository()
    #expect(picked.draft.name == "Typed")

    let cancelled = ProjectEditorViewModel(project: nil, service: ProjectFixture(), chooseFolder: { nil })
    cancelled.draft.workspace = "/tmp/typed"
    await cancelled.chooseWorkspace()
    #expect(cancelled.draft.workspace == "/tmp/typed" && cancelled.draft.repo.isEmpty)
}

@MainActor @Test func setupScriptPickKeepsAPathInsideTheProjectAndRunsItTheWayItCan() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder.appendingPathComponent("scripts"), withIntermediateDirectories: true)
    let runnable = folder.appendingPathComponent("scripts/setup.sh"), plain = folder.appendingPathComponent("scripts/plain.sh")
    for file in [runnable, plain] { try "echo hi\n".write(to: file, atomically: true, encoding: .utf8) }
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: runnable.path)
    var picked = runnable.path
    let model = ProjectEditorViewModel(project: nil, service: ProjectFixture(), chooseFolder: { nil }, chooseFile: { _ in picked })
    model.draft.workspace = folder.path
    await model.pickSetupScript()
    #expect(model.draft.worktreeSetup == "./scripts/setup.sh")
    picked = plain.path; await model.pickSetupScript()
    #expect(model.draft.worktreeSetup == "sh ./scripts/plain.sh")
    // Outside the project there is no copy in the worktree to run: refused, the draft kept.
    picked = "/usr/bin/true"; await model.pickSetupScript()
    #expect(model.draft.worktreeSetup == "sh ./scripts/plain.sh" && model.error != nil)
    #expect(ProjectEditorViewModel.setupCommand(relative: "my scripts/it's.sh", executable: true) == "'./my scripts/it'\"'\"'s.sh'")
    // A cancelled pick clears what an earlier one said and keeps the draft.
    let cancelling = ProjectEditorViewModel(project: nil, service: ProjectFixture(), chooseFolder: { nil }, chooseFile: { _ in nil })
    cancelling.draft.workspace = "/usr"
    await cancelling.pickSetupScript()
    #expect(cancelling.error == nil)
}

/// Git's record decides, not the disk: the worktree is checked out from it.
private struct TrackedFixture: ProjectService {
    let answer: TrackedFile
    func load(_ id: String) -> Project { Project(id: id, name: "P", repo: "", color: nil, workspace: "") }
    func save(_ draft: ProjectDraft, id: String?) -> Project { load(id ?? "p") }
    func delete(_ id: String) {}
    func detectRepository(_ path: String) -> String { "" }
    func trackedFile(workspace: String, rel: String) -> TrackedFile? { answer }
}

@MainActor @Test func setupScriptPickGoesByWhatGitRecordsAndWarnsWhenItIsNotCommitted() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let script = folder.appendingPathComponent("setup.sh")
    try "echo hi\n".write(to: script, atomically: true, encoding: .utf8)
    // Executable on disk, but git records 644: the worktree's copy will not run as ./setup.sh.
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
    let recorded = ProjectEditorViewModel(project: nil, service: TrackedFixture(answer: .init(tracked: true, executable: false)),
                                          chooseFolder: { nil }, chooseFile: { _ in script.path })
    recorded.draft.workspace = folder.path
    await recorded.pickSetupScript()
    #expect(recorded.draft.worktreeSetup == "sh ./setup.sh" && recorded.error == nil)
    let untracked = ProjectEditorViewModel(project: nil, service: TrackedFixture(answer: .init(tracked: false, executable: false)),
                                           chooseFolder: { nil }, chooseFile: { _ in script.path })
    untracked.draft.workspace = folder.path
    await untracked.pickSetupScript()
    #expect(untracked.draft.worktreeSetup == "sh ./setup.sh" && untracked.error?.contains("isn't committed") == true)
}

private struct IDEGuessFixture: ProjectService {
    func load(_ id: String) -> Project { Project(id: id, name: "", repo: "", color: nil, workspace: "") }
    func save(_ draft: ProjectDraft, id: String?) throws -> Project { load(id ?? "created") }
    func delete(_ id: String) {}
    func detectRepository(_ path: String) -> String { "o/r" }
    func detect(_ path: String) -> DetectedWorkspace {
        DetectedWorkspace(repo: "o/r", ide: path.hasSuffix("ios") ? "xcode" : path.hasSuffix("web") ? "vscode" : "")
    }
}

@MainActor @Test func newProjectGuessesItsIDEButNeverReplacesAPick() async {
    var folder = "/tmp/ios"
    let editor = ProjectEditorViewModel(project: nil, service: IDEGuessFixture(), chooseFolder: { folder })
    await editor.chooseWorkspace()
    #expect(editor.draft.ide == "xcode")
    folder = "/tmp/web"
    await editor.chooseWorkspace()
    #expect(editor.draft.ide == "vscode")
    folder = "/tmp/other"
    await editor.chooseWorkspace()
    #expect(editor.draft.ide == "")
    editor.draft.ide = "zed"
    folder = "/tmp/ios"
    await editor.chooseWorkspace()
    #expect(editor.draft.ide == "zed")

    let existing = ProjectEditorViewModel(project: Project(id: "p", name: "P", repo: "", color: nil, workspace: "/tmp/x", ide: "cursor"),
                                          service: IDEGuessFixture(), chooseFolder: { "/tmp/ios" })
    await existing.chooseWorkspace()
    #expect(existing.draft.ide == "cursor")
    #expect(existing.ideChoices.last?.title == "Cursor" && !IDEChoice.all.contains { $0.id == "cursor" || $0.id == "windsurf" })
}

private actor GitlessFixture: ProjectService {
    var saved: [ProjectDraft] = []
    func load(_ id: String) -> Project { Project(id: id, name: "", repo: "", color: nil, workspace: "") }
    func save(_ draft: ProjectDraft, id: String?) -> Project {
        saved.append(draft)
        return Project(id: "created", name: draft.name, repo: "", color: nil, workspace: draft.workspace)
    }
    func delete(_ id: String) {}
    func detectRepository(_ path: String) -> String { "" }
    func detect(_ path: String) -> DetectedWorkspace { DetectedWorkspace(repo: "", ide: "", git: !path.hasSuffix("notes")) }
}

@MainActor @Test func aNewProjectInAFolderWithoutGitIsCreatedOnlyOnceGitIsToBeSetUp() async {
    let service = GitlessFixture()
    let editor = ProjectEditorViewModel(project: nil, service: service, chooseFolder: { "/tmp/notes" })
    await editor.chooseWorkspace()
    #expect(editor.needsGit && !editor.canSave && editor.error == nil)
    editor.draft.initGit = true
    #expect(editor.canSave)
    await editor.save()
    #expect(await service.saved.map(\.initGit) == [true])

    // A folder typed and never detected is detected on Create, and not created without git.
    var folder = "/tmp/other/notes"
    let typed = ProjectEditorViewModel(project: nil, service: service, chooseFolder: { folder })
    typed.draft.name = "Notes"; typed.draft.workspace = folder
    await typed.save()
    #expect(typed.needsGit && !typed.canSave)
    #expect(await service.saved.count == 1)
    // The box checked for one folder is unchecked for the next.
    typed.draft.initGit = true
    folder = "/tmp/more/notes"
    await typed.chooseWorkspace()
    #expect(typed.needsGit && !typed.draft.initGit && !typed.canSave)
}

/// New Folder makes a folder named after the project where the person says, always with git, and
/// takes nothing from a folder chosen before it.
@MainActor @Test func aNewProjectsFolderIsMadeNamedAfterIt() async {
    let service = GitlessFixture()
    let editor = ProjectEditorViewModel(project: nil, service: service, chooseFolder: { "/tmp/notes" },
                                        chooseLocation: { $0 == "/tmp/work" ? "/tmp/else" : nil })
    await editor.chooseWorkspace()
    #expect(editor.needsGit && !editor.canSave)
    editor.draft.name = ""
    editor.createsFolder = true
    #expect(editor.newFolder == nil && !editor.needsGit && !editor.canSave, "a folder needs a name")
    editor.draft.name = "My App"
    #expect(!editor.canSave, "and a place")
    editor.location = "/tmp/work"
    #expect(editor.newFolder == "/tmp/work/My-App" && editor.canSave)
    await editor.pickLocation()
    #expect(editor.location == "/tmp/else")
    await editor.pickLocation()
    #expect(editor.location == "/tmp/else", "a pick cancelled changes nothing")
    await editor.save()
    let saved = await service.saved
    #expect(saved.map(\.workspace) == ["/tmp/else/My-App"] && saved.map(\.createFolder) == [true] && saved.map(\.repo) == [""])

    // Back on Existing Folder, the one chosen is as it was, and is still asked about.
    let back = ProjectEditorViewModel(project: nil, service: service, chooseFolder: { "/tmp/notes" })
    await back.chooseWorkspace()
    back.createsFolder = true; back.createsFolder = false
    #expect(back.draft.workspace == "/tmp/notes" && back.needsGit && !back.canSave)
}

/// Clone Repository clones into a folder named after the repository, where the person says, and names the
/// project after it until a name is typed.
@MainActor @Test func aClonedProjectIsNamedAfterItsRepository() async {
    let service = GitlessFixture()
    let editor = ProjectEditorViewModel(project: nil, service: service, chooseFolder: { "/tmp/notes" })
    editor.source = .clone
    editor.location = "/tmp/work"
    #expect(!editor.canSave, "a repository to clone")
    editor.cloneRepo = "git@github.com:acme/web-app.git"
    #expect(editor.draft.name == "web-app" && editor.newFolder == "/tmp/work/web-app" && editor.canSave)
    editor.draft.name = "Website"
    editor.cloneRepo = "acme/site"
    #expect(editor.draft.name == "Website" && editor.newFolder == "/tmp/work/site", "a typed name stays; the folder is the repository's")
    await editor.save()
    let saved = await service.saved
    #expect(saved.map(\.cloneRepo) == ["acme/site"] && saved.map(\.workspace) == ["/tmp/work/site"] && saved.map(\.createFolder) == [false])

    let back = ProjectEditorViewModel(project: nil, service: service, chooseFolder: { "/tmp/app" })
    back.source = .clone; back.cloneRepo = "acme/site"
    back.source = .existing
    await back.chooseWorkspace()
    await back.save()
    #expect(await service.saved.last?.cloneRepo == "", "only Clone Repository clones")
}

@MainActor @Test func aFolderIsNamedSafelyAfterItsProjectAndOfferedBesideTheNewestOne() throws {
    #expect(ProjectEditorViewModel.folderName(for: "  My  new/app: two ") == "My-new-app-two")
    #expect(ProjectEditorViewModel.folderName(for: "..-hidden") == "hidden")
    #expect(ProjectEditorViewModel.folderName(for: " / ").isEmpty && ProjectEditorViewModel.folderName(for: "..").isEmpty)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("cascade-location-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let here = root.appendingPathComponent("app").path
    #expect(ProjectEditorViewModel.location(beside: ["/tmp/old/app", here, "/gone/away/app", ""]) == root.path)
    #expect(ProjectEditorViewModel.location(beside: []).hasPrefix(NSHomeDirectory()))
}

/// A project moved in Settings to a folder without git waits for the box as a new one does, and
/// its repository is left as the person set it. Saving anything else asks nothing.
@MainActor @Test func aProjectMovedToAFolderWithoutGitSavesOnlyOnceGitIsToBeSetUp() async {
    let service = GitlessFixture()
    let existing = Project(id: "p", name: "P", repo: "me/p", color: nil, workspace: "/tmp/p")
    let editor = ProjectEditorViewModel(project: existing, service: service, chooseFolder: { "/tmp/notes" })
    editor.draft.name = "Renamed"
    #expect(!editor.needsGit && editor.canSave)
    await editor.pickFolder()
    await editor.save()
    #expect(editor.needsGit && !editor.canSave && editor.draft.repo == "me/p")
    #expect(await service.saved.isEmpty)
    editor.draft.initGit = true
    await editor.save()
    #expect(await service.saved.map(\.initGit) == [true])
}

/// A folder whose `.git` went away after it was detected: the backend refuses the save, and the next
/// Save asks again rather than trusting the answer kept, so the box to set git up is offered.
private actor StaleGitFixture: ProjectService {
    var git = true
    var saved: [ProjectDraft] = []
    func loseGit() { git = false }
    func load(_ id: String) -> Project { Project(id: id, name: "", repo: "", color: nil, workspace: "") }
    func save(_ draft: ProjectDraft, id: String?) throws -> Project {
        guard git || draft.initGit else { throw ChatFirstMessage.Failure(message: "The project folder isn’t a git repository.") }
        saved.append(draft)
        return Project(id: "created", name: draft.name, repo: "", color: nil, workspace: draft.workspace)
    }
    func delete(_ id: String) {}
    func detectRepository(_ path: String) -> String { "" }
    func detect(_ path: String) -> DetectedWorkspace { DetectedWorkspace(repo: "", ide: "", git: git) }
}

@MainActor @Test func aSaveRefusedForGitAsksAboutTheFolderAgain() async {
    let service = StaleGitFixture()
    let editor = ProjectEditorViewModel(project: nil, service: service, chooseFolder: { "/tmp/a" })
    await editor.chooseWorkspace()
    #expect(!editor.needsGit)
    await service.loseGit()
    await editor.save()
    #expect(editor.error != nil && !editor.needsGit)
    await editor.save()
    #expect(editor.needsGit && !editor.canSave, "asked again, the folder needs git set up")
    editor.draft.initGit = true
    await editor.save()
    #expect(await service.saved.map(\.initGit) == [true])
}

/// New Project keeps its height whichever way its folder comes, so the sheet does not jump as one is picked; Jira is its last card.
@MainActor @Test func theNewProjectSheetKeepsItsHeightWhereverItsFolderComesFrom() async throws {
    let editor = ProjectEditorViewModel(project: nil, service: GitlessFixture(), chooseFolder: { "/tmp/notes" })
    let controller = NewProjectController(model: editor) {}
    let view = controller.view
    var heights: [CGFloat] = []
    for source in [ProjectEditorViewModel.FolderSource.existing, .new, .clone, .existing] {
        editor.source = source
        for _ in 0..<5 { await Task.yield(); try await Task.sleep(for: .milliseconds(10)) }
        view.layoutSubtreeIfNeeded()
        heights.append(view.fittingSize.height)
    }
    #expect(Set(heights).count == 1, "\(heights)")
    let sections = (view as? NSStackView)?.arrangedSubviews.compactMap { $0 as? FormSection } ?? []
    #expect(sections.count == 3 && sections.last?.first(NSTextField.self) { $0.stringValue == "Jira" } != nil)
}
