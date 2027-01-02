import AppKit
import Testing

private actor Git: SessionCreating {
    private(set) var drafts: [SessionDraft] = []
    func references(_ project: Project) -> GitReferences { GitReferences(branches: [.init(name: "main")], defaultBranch: "main", worktrees: []) }
    func fetchedReferences(_ project: Project) -> GitReferences? { nil }
    func resolvePage(_ raw: String, project: Project, draft: SessionDraft) -> SessionDraft { draft }
    func create(project: Project, draft: SessionDraft) -> WorkspaceSession {
        drafts.append(draft)
        return WorkspaceSession(id: "s", projectId: project.id, workspace: project.workspace, worktree: "/tmp/w", title: draft.title, branch: draft.branch, url: "", createdAt: nil)
    }
    func switchMainCheckout(to branch: String, project: Project) {}
}

/// The backend's two lists, and what was asked of them.
private actor Lists: ChatServing {
    private(set) var asked: [String] = []
    func rpc(_ method: String, params: JSONValue) -> JSONValue {
        asked.append("\(method) \(params["cwd"]?.string ?? "") \(params["query"]?.string ?? params["provider"]?.string ?? "")")
        switch method {
        case "provider.listCommands":
            return ["commands": [["name": "code-review", "description": "Review the diff"], ["name": "review"], ["name": "compact"]]]
        case "projects.searchEntries":
            return ["entries": [["path": "Sources/App Main.swift", "kind": "file", "parentPath": "Sources"], ["path": "Sources", "kind": "directory"]]]
        default: return .null
        }
    }
}

/// New Task's box: its model and the field, as its view joins them.
@MainActor private final class Start {
    let git = Git(), lists = Lists()
    let model: ProjectComposerModel
    let view = ComposerScrollView(frame: NSRect(x: 0, y: 0, width: 300, height: 60))
    let coordinator = ChatComposerField.Coordinator()
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 60), styleMask: [.titled], backing: .buffered, defer: true)
    var prompts: [String?] = []
    var text: ComposerTextView { view.textView }

    init(_ agent: SessionAgent = .claude) async {
        model = ProjectComposerModel(project: Project(id: "p", name: "P", repo: "o/r", color: nil, workspace: "/work"), agent: agent, operations: git)
        model.completion.source = .init(lists)
        model.onAction = { [weak self] in if case .created(_, let prompt, _) = $0 { self?.prompts.append(prompt) } }
        window.isReleasedWhenClosed = false
        window.contentView = view
        // Being written in: a change to a text that is not ends its editing, which closes the menu.
        window.makeFirstResponder(text)
        text.delegate = coordinator
        text.composer = coordinator
        coordinator.textView = text
        coordinator.chat = model
        await model.loadReferences()
    }
    func type(_ value: String) { text.insertText(value, replacementRange: text.selectedRange()) }
    func press(_ selector: Selector) {
        text.doCommand(by: selector)
        coordinator.show(text: model.text, files: model.attachments, caret: model.caret)
    }
    func menu() async throws -> [String] {
        for _ in 0..<200 where model.completion.menu == nil { try await Task.sleep(for: .milliseconds(5)) }
        return model.completion.menu?.groups.flatMap(\.rows).map(\.title) ?? []
    }
}

@MainActor @Test func slashAndAtAreReadWhereTheyBeginAWord() {
    typealias Trigger = ComposerCompletion.Trigger
    #expect(Trigger.at(4, in: "/rev") == .init(kind: .command, start: 0, query: "rev"))
    #expect(Trigger.at(1, in: "/") == .init(kind: .command, start: 0, query: ""))
    #expect(Trigger.at(8, in: "fix /rev") == .init(kind: .command, start: 4, query: "rev"), "Offered anywhere a word starts")
    #expect(Trigger.at(8, in: "fix /rev")?.opens == false)
    #expect(Trigger.at(6, in: "a/b/cd") == nil)
    #expect(Trigger.at(8, in: "/usr/bin") == nil, "A path is no command")
    #expect(Trigger.at(8, in: "fix @App") == .init(kind: .file, start: 4, query: "App"))
    #expect(Trigger.at(5, in: "a@b.c") == nil)
    #expect(Trigger.at(3, in: "\u{FFFC}@A") == .init(kind: .file, start: 1, query: "A"), "Right after a file")
    #expect(Trigger.at(nil, in: "/rev") == nil, "Nor while text is selected")
}

@MainActor @Test func aCommandIsPickedWithTheKeysInNewTask() async throws {
    let start = await Start()
    start.type("/")
    #expect(try await start.menu() == ["Code Review", "Review", "Compact"])
    start.type("rev")
    #expect(try await start.menu() == ["Review", "Code Review"], "What begins with it first")
    start.press(#selector(NSResponder.moveDown(_:)))
    start.press(#selector(NSResponder.insertNewline(_:)))
    #expect(start.model.text == "/code-review " && start.text.string == "/code-review " && start.model.completion.menu == nil)
    #expect(await start.git.drafts.isEmpty, "Return picked; it did not start")
    await start.model.submit()
    #expect(start.prompts == ["/code-review"])
}

/// The rest of the lit command is shown after the caret and written by Tab, anywhere a word starts; the chat's own commands, which
/// run only where they open the message, are offered only there.
@MainActor @Test func theLitCommandsRestIsHintedAndTabWritesIt() async throws {
    let start = await Start()
    start.type("/rev")
    #expect(try await start.menu() == ["Review", "Code Review"])
    #expect(start.model.completion.hint == "iew")
    start.press(#selector(NSResponder.moveDown(_:)))
    #expect(start.model.completion.hint == nil, "Code Review does not begin with rev")
    start.press(#selector(NSResponder.moveUp(_:)))
    start.press(#selector(NSResponder.insertTab(_:)))
    #expect(start.model.text == "/review " && start.model.completion.hint == nil)
    start.type("please /rev")
    #expect(try await start.menu() == ["Review"])
    #expect(start.model.completion.hint == "iew")
    start.press(#selector(NSResponder.insertTab(_:)))
    #expect(start.model.text == "/review please /review " && start.model.completion.hint == nil)

    // Only names that begin with it, further on; and Return there sends, not picks.
    start.type("and /view")
    try await Task.sleep(for: .milliseconds(50))
    #expect(start.model.completion.menu == nil, "code-review holds view, but does not begin with it")
    start.type(" /rev")
    #expect(try await start.menu() == ["Review"])
    #expect(!start.model.completion.returnPicks)
    // Words after the caret: no hint drawn over them.
    start.model.edit("/rev later", files: [], caret: 4)
    start.coordinator.show(text: start.model.text, files: [], caret: 4)
    #expect(try await start.menu().first == "Review")
    #expect(start.model.completion.hint == nil && start.model.completion.returnPicks)

    let own = ComposerCompletion.Menu.Row(id: "command:model", kind: ComposerCompletion.chatCommandKind, title: "Model", name: "model")
    let theirs = ComposerCompletion.Source.command("review", detail: nil)
    #expect(ComposerCompletion.offered([own, theirs], at: .init(kind: .command, start: 0, query: "")) == [own, theirs])
    #expect(ComposerCompletion.offered([own, theirs], at: .init(kind: .command, start: 4, query: "")) == [theirs])
    #expect(ComposerCompletion.offered([own, theirs], at: .init(kind: .command, start: 4, query: "view")).isEmpty)
}

@MainActor @Test func escapeClosesTheMenuUntilAnotherWordAndReturnIsTheTextsAgain() async throws {
    let start = await Start()
    start.type("see @App")
    #expect(try await start.menu() == ["App Main.swift", "Sources"])
    start.press(#selector(NSResponder.cancelOperation(_:)))
    start.type("x")
    try await Task.sleep(for: .milliseconds(50))
    #expect(start.model.completion.menu == nil)
    start.type(" @S")
    #expect(try await start.menu().isEmpty == false)
    start.press(#selector(NSResponder.insertTab(_:)))
    #expect(start.model.text == "see @Appx @\"Sources/App Main.swift\" ", "Quoted, for its space")
    #expect(await start.lists.asked.last == "projects.searchEntries /work S")
}

@MainActor @Test func codexIsOfferedFilesAndNoCommandsAndAShellNeither() async throws {
    let codex = await Start(.codex)
    codex.type("/")
    codex.press(#selector(NSResponder.deleteBackward(_:)))
    codex.type("@")
    #expect(try await codex.menu().count == 2)
    #expect(await codex.lists.asked == ["projects.searchEntries /work "])
    let shell = await Start(.shell)
    shell.type("@a")
    try await Task.sleep(for: .milliseconds(50))
    #expect(await shell.lists.asked.isEmpty)
    #expect(!shell.model.canAttach)
}

@MainActor @Test func aTasksFilesAreNamedInItsPromptAndNotInItsBranch() async throws {
    let start = await Start()
    start.model.edit("Fix this  now", files: [], caret: 9)
    start.model.attach(ChatAttachmentReader.files([URL(fileURLWithPath: "/tmp/a b.png")]))
    #expect(start.model.attachments.map(\.name) == ["a b.png"] && start.model.canStart)
    await start.model.submit()
    let draft = try #require(await start.git.drafts.first)
    #expect(draft.branch == "fix-this-now" && !draft.title.contains("\u{FFFC}"))
    #expect(start.prompts == ["Fix this @\"/tmp/a b.png\" now"] && draft.prompt == start.prompts[0])
    #expect(start.model.text.isEmpty && start.model.attachments.isEmpty)

    start.model.attach(ChatAttachmentReader.files([URL(fileURLWithPath: "/tmp/c.txt")]))
    await start.model.submit()
    #expect(start.prompts.last == "@/tmp/c.txt", "A file alone is a prompt")

    start.model.edit("ls", files: [], caret: 2)
    start.model.attach(ChatAttachmentReader.files([URL(fileURLWithPath: "/tmp/c.txt")]))
    start.model.select(.shell)
    #expect(start.model.attachments.isEmpty && start.model.text == "ls", "A shell takes none")
}

/// A CLI's commands, slow to read.
private actor SlowCommands {
    var names = ["review"]
    private(set) var reads = 0
    func set(_ names: [String]) { self.names = names }
    func read() async -> [ComposerCompletion.Menu.Row] {
        reads += 1
        let now = names
        try? await Task.sleep(for: .milliseconds(100))
        return now.map { .init(id: $0, kind: "command", title: "/" + $0, name: $0) }
    }
}

/// The commands are read again as the menu opens, and typing on does not give that read up.
@MainActor @Test func typingOnKeepsTheReadOfTheCommands() async throws {
    let commands = SlowCommands(), completion = ComposerCompletion(), place = ComposerCompletion.Place(agent: "claude", folder: "/work")
    completion.source = .init(commands: { _, _ in await commands.read() }, files: { _, _ in [] })
    func shown() -> [String] { completion.menu?.groups.flatMap(\.rows).map(\.id) ?? [] }
    completion.update("/", caret: 1, in: place)
    completion.update("/r", caret: 2, in: place)
    for _ in 0..<200 where shown().isEmpty { try await Task.sleep(for: .milliseconds(10)) }
    #expect(shown() == ["review"])
    #expect(await commands.reads == 1)
    completion.update("", caret: 0, in: place)
    await commands.set(["review", "new"])
    completion.update("/", caret: 1, in: place)
    completion.update("/n", caret: 2, in: place)
    for _ in 0..<200 where shown() != ["new"] { try await Task.sleep(for: .milliseconds(10)) }
    #expect(shown() == ["new"])
    #expect(await commands.reads == 2)
}

/// A letter deleted from a command: the view is told at once, with the hint for the text as it is now. A turn later, the field was
/// drawn once with the last hint after the new text ("/re" as "/reiew").
@MainActor @Test func aDeletedLetterGivesItsHintWithTheKeystroke() async throws {
    let start = await Start()
    var told: [String?] = []
    start.coordinator.reported = { told.append(start.model.completion.hint) }
    start.type("/rev")
    #expect(try await start.menu() == ["Review", "Code Review"])
    told = []
    start.text.deleteBackward(nil)
    #expect(start.text.string == "/re")
    #expect(told.last == "view", "told with the keystroke, already worked out")
}

/// A terminal keybind does in the message box what its bytes do at a shell's prompt: the defaults' ESC Return starts a line and ^U
/// clears one, ^W takes a word back, ^A goes to the line's start, text is typed, and Return sends.
@MainActor @Test func aTerminalKeybindEditsTheMessageAsAtAShellsPrompt() throws {
    let view = NSTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 100))
    view.string = "hello big world"
    view.setSelectedRange(NSRange(location: 15, length: 0))
    var sent = 0
    func type(_ binding: String) throws {
        ComposerKeybinds.type(try #require(TerminalStyle.bytes(binding)), in: view) { sent += 1 }
    }
    try type(#"\x17"#)
    #expect(view.string == "hello big ")
    try type(#"\x15"#)
    #expect(view.string == "")
    try type(#"one\x1b\rtwo"#)
    #expect(view.string == "one\ntwo")
    try type(#"\x01"#)
    #expect(view.selectedRange().location == 4)
    try type(#"\r"#)
    #expect(sent == 1 && view.string == "one\ntwo")
    // The kitty keyboard's Shift-Return and xterm's Option-Left; one the box cannot do is not done at all, so the key keeps its own.
    #expect(ComposerKeybinds.steps(try #require(TerminalStyle.bytes(#"\x1b[13;2u"#))) == [.newline])
    #expect(ComposerKeybinds.steps(try #require(TerminalStyle.bytes(#"\x1b[1;3D"#))) == [.command(#selector(NSResponder.moveWordLeft(_:)))])
    for unknown in [#"\x1b[5~"#, #"x\x07"#, #"\x1bq"#] {
        #expect(!ComposerKeybinds.type(try #require(TerminalStyle.bytes(unknown)), in: view) { sent += 1 }, "\(unknown)")
    }
    #expect(view.string == "one\ntwo" && sent == 1)
}
