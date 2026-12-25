import SwiftUI

@MainActor @Observable
final class SessionActionModel {
    let action: SessionAction
    let sessions: SessionsViewModel
    var name = ""
    var project = ""
    var branch = ""
    var agent = SessionAgent.claude
    var prompt = ""
    var repo = ""
    var folders: CommandReply?
    var detection: CommandReply?
    private(set) var plan: CommandReply?
    private(set) var busy = false
    var error: String?

    init(action: SessionAction, sessions: SessionsViewModel) {
        self.action = action
        self.sessions = sessions
        switch action {
        case .create(let preferred):
            project = preferred ?? sessions.snapshot?.projects.first?.id ?? ""
        case .rename(let session): name = session.label
        default: break
        }
    }

    func load(_ path: String? = nil) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        error = nil
        do {
            switch action {
            case .remove(let session):
                let result = try await sessions.perform(.init(op: .removal, task: session.id))
                guard result.sessions?.contains(session.id) == true, result.removesWorktree != nil,
                      result.holders != nil, result.paneChats != nil else {
                    throw RemoteError(message: "The Mac didn’t return a complete removal plan.")
                }
                plan = result
            case .project:
                detection = nil
                folders = try await sessions.perform(.init(op: .folders, args: .init(path: path)))
            default: break
            }
        } catch { self.error = error.localizedDescription }
    }

    func detect() async {
        guard let path = folders?.path, !busy else { return }
        busy = true
        defer { busy = false }
        error = nil
        do {
            detection = try await sessions.perform(.init(op: .detect, args: .init(path: path)))
            name = (path as NSString).lastPathComponent
            repo = detection?.repo ?? ""
        } catch { self.error = error.localizedDescription }
    }

    var handoffProblem: String? {
        guard case .handoff(let session, let target) = action else { return nil }
        guard session.handoffTargets.contains(target),
              sessions.snapshot?.tasks.first(where: { $0.id == session.id })?.cli == session.cli else {
            return "The task changed. Reopen its menu to switch agents."
        }
        let state = sessions.state(for: session)
        if state?.needsInput == true { return "Answer the question in Terminal before switching agents." }
        if state?.busy == true { return "Wait for the agent to finish before switching." }
        return nil
    }

    var command: SessionCommand? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        switch action {
        case .create:
            let branch = branch.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !project.isEmpty, !branch.isEmpty else { return nil }
            return .init(op: .create, project: project, args: .init(branch: branch, cli: agent.rawValue,
                         prompt: agent == .shell ? nil : prompt))
        case .project:
            guard let path = folders?.path, let detection, detection.git != false, !trimmed.isEmpty else { return nil }
            return .init(op: .createProject, args: .init(name: trimmed, workspace: path, repo: repo,
                         ide: detection.ide, initGit: false, createFolder: false))
        case .rename(let session):
            guard !trimmed.isEmpty, trimmed.count <= 200 else { return nil }
            return .init(op: .rename, task: session.id, args: .init(name: trimmed))
        case .remove(let session):
            guard let ids = plan?.sessions else { return nil }
            return .init(op: .remove, task: session.id, args: .init(sessions: ids))
        case .start(let session): return .init(op: .start, task: session.id)
        case .fork(let session): return .init(op: .fork, task: session.id)
        case .handoff(let session, let target):
            guard handoffProblem == nil else { return nil }
            return .init(op: .handoff, task: session.id, args: .init(cli: target.rawValue, from: session.cli))
        }
    }

    func submit(_ done: (CommandReply) -> Void) async {
        guard !busy, let command else { return }
        busy = true
        defer { busy = false }
        error = nil
        do { done(try await sessions.perform(command)) }
        catch { self.error = error.localizedDescription }
    }
}

struct SessionActionView: View {
    @State private var form: SessionActionModel
    let done: (CommandReply) -> Void
    let pushed: Bool
    @State private var confirming = false
    @Environment(\.dismiss) private var dismiss

    init(action: SessionAction, model: SessionsViewModel, pushed: Bool = false, done: @escaping (CommandReply) -> Void) {
        _form = State(initialValue: SessionActionModel(action: action, sessions: model))
        self.pushed = pushed
        self.done = done
    }

    var body: some View {
        Form {
            Section { LabeledContent("Mac", value: form.sessions.mac.name) }
            switch form.action {
            case .create:
                Section {
                    if form.project.isEmpty { Text("Add a project on this Mac first.") }
                    else {
                        Picker("Project", selection: $form.project) {
                            ForEach(form.sessions.snapshot?.projects ?? [], id: \.id) { Text($0.name).tag($0.id) }
                        }
                        Picker("Agent", selection: $form.agent) {
                            ForEach(SessionAgent.allCases, id: \.self) { Text($0.label).tag($0) }
                        }
                        TextField("Branch name (required)", text: $form.branch).autocorrectionDisabled().textInputAutocapitalization(.never)
                        if form.agent != .shell {
                            TextField("First message (optional)", text: $form.prompt, axis: .vertical).lineLimit(3...8)
                        }
                    }
                }
            case .project: projectForm
            case .rename:
                TextField("Task name", text: $form.name)
            case .remove(let session): removal(session)
            case .fork(let session):
                Text("Fork “\(session.label)” into a new worktree and start a copy of the conversation?")
            case .handoff(let session, let target):
                Text("Continue “\(session.label)” in \(target.label)? The Mac will stop the current task’s shell, keep your changes in the same worktree and give \(target.label) a recap of the conversation.")
                if let problem = form.handoffProblem, !form.busy {
                    Text(problem).foregroundStyle(.secondary)
                }
            case .start(let session):
                Text("Start “\(session.label)” on \(form.sessions.mac.name)?")
            }
            if let error = form.error { Text(error).foregroundStyle(.red) }
            if form.busy { ProgressView("Waiting for Mac…") }
            else if form.command != nil {
                if case .remove(let session) = form.action {
                    Button(form.action.title, role: .destructive) { confirming = true }
                        .alert("Remove “\(session.label)”?", isPresented: $confirming) {
                            Button("Remove Task", role: .destructive) { Task { await form.submit(done) } }
                            Button("Cancel", role: .cancel) {}
                        } message: {
                            if form.plan?.removesWorktree == true {
                                Text("This deletes the worktree and any uncommitted changes. This can’t be undone.")
                            } else { Text("The worktree will be kept.") }
                        }
                } else {
                    Button(form.action.title) { Task { await form.submit(done) } }
                }
            } else if form.error != nil { Button("Try Again") { Task { await form.load(form.folders?.path) } } }
        }
        .disabled(form.busy)
        .interactiveDismissDisabled(form.busy)
        .navigationTitle(form.action.title)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(form.busy)
        .toolbar {
            if !pushed {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(form.busy)
                }
            }
        }
        .task { await form.load() }
    }

    @ViewBuilder private var projectForm: some View {
        if let folder = form.folders, let path = folder.path {
            Section("Workspace") {
                Text(path).font(.callout.monospaced())
                if form.detection != nil {
                    Button("Change Folder") { form.detection = nil }
                    TextField("Project name", text: $form.name)
                    TextField("GitHub owner/repo (optional)", text: $form.repo)
                        .autocorrectionDisabled().textInputAutocapitalization(.never)
                    if form.detection?.git == false { Text("Choose a Git repository or initialize this folder on the Mac first.").foregroundStyle(.secondary) }
                } else {
                    Button("Choose This Folder") { Task { await form.detect() } }
                    if let parent = folder.parent {
                        Button("Go Up", systemImage: "arrow.up") { Task { await form.load(parent) } }
                    }
                    if let home = folder.home, home != path {
                        Button("Home", systemImage: "house") { Task { await form.load(home) } }
                    }
                }
            }
            if form.detection == nil {
                Section("Folders") {
                    ForEach(folder.folders ?? [], id: \.self) { name in
                        Button(name, systemImage: "folder") { Task { await form.load((path as NSString).appendingPathComponent(name)) } }
                    }
                }
            }
        }
    }

    @ViewBuilder private func removal(_ session: Session) -> some View {
        if let plan = form.plan {
            Section("Tasks to remove") {
                ForEach(plan.sessions ?? [], id: \.self) { id in
                    Text(form.sessions.snapshot?.tasks.first { $0.id == id }?.label ?? id)
                }
                Text(session.worktree).font(.footnote.monospaced())
                if plan.removesWorktree == true {
                    Text("This deletes the worktree and any uncommitted changes. This can’t be undone.").foregroundStyle(.red)
                } else { Text("The worktree will be kept.") }
                if let holders = plan.holders, !holders.isEmpty { Text("Also in use by \(holders.joined(separator: ", ")).") }
                if let count = plan.paneChats, count > 0 { Text("Affected pane chats: \(count)") }
            }
        }
    }
}
