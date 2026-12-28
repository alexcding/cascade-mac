import Foundation

/// `cascade-control`'s hold on the app (`crates/cascade-backend/src/control.rs`): a local program
/// asks the backend, which tells the app as a `control` event, and the app answers. `look` says what
/// is on screen as voice control's model sees it; `do` runs actions as voice control does, each as
/// the same key or click would, and says how each went.
extension AppViewModel {
    /// At launch: voice control left on listens again, and `cascade-control` is put on the
    /// terminals' PATH. A test's app does neither, and never opens the microphone.
    func startVoiceControl() {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        // Recordings an earlier run left (a crash, a phrase cut off) are not kept.
        try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory.appendingPathComponent("CascadeVoice", isDirectory: true))
        voice.restore()
        Task.detached(priority: .utility) { AppViewModel.installControlTool() }
    }

    /// Puts `cascade-control` in `~/.cascade/bin`, Cascade's own folder, which its terminals have on
    /// their PATH (`cascade-ptyd`): rewritten when this build's differs, so it is the running app's.
    nonisolated static func installControlTool(home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        guard let source = Bundle.main.url(forResource: "cascade-control", withExtension: nil),
              let script = try? Data(contentsOf: source) else { return }
        let folder = home.appending(path: ".cascade/bin", directoryHint: .isDirectory)
        let target = folder.appending(path: "cascade-control")
        do {
            // Written only when it differs; made runnable every time, so one that lost its mode (a
            // write cut short before it was set) is mended.
            if (try? Data(contentsOf: target)) != script {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try script.write(to: target, options: .atomic)
            }
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target.path)
        } catch {
            voiceLog.error("control: could not install cascade-control: \(error.localizedDescription, privacy: .public)")
        }
    }

    func receiveControl(_ event: ServerEvent) {
        // Voice control's tasks hear every event through here too.
        receiveVoiceTasks(event)
        guard event.type == "control", let key = event.key, let op = event.op, let api else { return }
        Task { [weak self] in
            guard let self else { return }
            // The first ask: the pages are given a moment to give what they show.
            if AppControl.prepare() { try? await Task.sleep(for: .milliseconds(500)) }
            let started = Date()
            let result: JSONValue = switch op {
            case "do": await doControl(event.args ?? .null)
            case "tree": .object(["ok": .bool(true), "tree": .string(AppControl.program.dump())])
            case "log":
                .object(["ok": .bool(true), "log": .string(voice.journalText + "\nPointer speaker: \(voice.speaker.state)")])
            default: await look()
            }
            // Kept in voice control's log beside what voice did; reading the log is not.
            if op != "log" { voice.note(String(format: "cascade-control \(op)\(op == "do" ? " \(Self.brief(event.args))" : "") → \(Self.brief(result)) (%.2f s)",
                              Date().timeIntervalSince(started))) }
            let body = try? JSONEncoder().encode(Answer(key: key, result: result))
            if let body { _ = try? await api.post(Routes.CONTROL_RESULT, json: body, timeout: 10) }
        }
    }

    /// A JSON value in a line, cut short.
    private static func brief(_ value: JSONValue?) -> String {
        guard let value, let data = try? JSONEncoder().encode(value), let text = String(data: data, encoding: .utf8) else { return "" }
        if case .object(let fields) = value, fields["elements"] != nil {
            if case .array(let elements)? = fields["elements"] { return "\(elements.count) elements" }
        }
        return text.count > 160 ? String(text.prefix(160)) + "…" : text
    }

    private struct Answer: Encodable {
        let key: String
        let result: JSONValue
    }

    private func look() async -> JSONValue {
        let targets = await targets(on: AppControl.program)
        func named(_ items: [VoiceTargets.Named]) -> JSONValue { .array(items.map { .object(["id": .string($0.id), "name": .string($0.name)]) }) }
        return .object([
            "ok": .bool(true),
            "current": targets.current.map(JSONValue.string) ?? .null,
            "sessions": named(targets.sessions),
            "tabs": named(targets.tabs),
            "tools": .array(targets.tools.map { .string($0.rawValue) }),
            "commands": named(targets.commands.map { .init(id: $0.rawValue, name: $0.title.replacingOccurrences(of: "…", with: "")) }),
            "elements": .array(targets.elements.map { element in
                var fields: [String: JSONValue] = ["id": .string(element.id), "kind": .string(element.kind), "label": .string(element.label)]
                if let value = element.value { fields["value"] = .string(value) }
                if let window = element.window { fields["window"] = .string(window) }
                if let at = element.at { fields["at"] = .string(at) }
                if let near = element.near { fields["near"] = .string(near) }
                if let menu = element.menu { fields["menu"] = .array(menu.map(JSONValue.string)) }
                return .object(fields)
            }),
        ])
    }

    /// How long `do` waits for a pause in the person's use of the Mac: within the backend's wait for
    /// an answer (`control.rs`, 20 s).
    static let programWait: TimeInterval = 12

    /// Each action in turn, a moment apart, stopping at the first that fails.
    private func doControl(_ actions: JSONValue) async -> JSONValue {
        guard let data = try? JSONEncoder().encode(actions),
              let parsed = try? JSONDecoder().decode([VoiceWire.Reply.Action].self, from: data) else {
            return .object(["ok": .bool(false), "error": .string("actions must be a list of {action, target, text, submit}")])
        }
        var commands: [VoiceCommand] = []
        for (index, action) in parsed.enumerated() {
            let reply = VoiceWire.Reply(for_app: true, actions: [action], understood: "")
            guard let command = VoiceWire.intent(reply).commands.first else {
                return .object(["ok": .bool(false), "done": .number(0), "error": .string("action \(index + 1) (\(action.action) \(action.target)) is not one Cascade knows")])
            }
            // What only a person may do is refused at once, not after waiting for a pause.
            do { try refuseForAPerson(command, on: AppControl.program) } catch {
                return .object(["ok": .bool(false), "done": .number(0), "error": .string("action \(index + 1): \(error.localizedDescription)")])
            }
            commands.append(command)
        }
        // As a woken task does: it acts only once your hands have left mouse and keys alone a
        // moment, stops when you take them up, and draws an arrow of its own, never moving yours.
        guard await voice.pauseForProgram(within: Self.programWait) else {
            return .object(["ok": .bool(false), "done": .number(0), "error": .string("the person is using the Mac: nothing was done; try again later")])
        }
        let acting = Date()
        FakeCursor.shared.holdOwnArrow()
        defer { FakeCursor.shared.releaseOwnArrow() }
        var done = 0
        for (index, command) in commands.enumerated() {
            if index > 0 { try? await Task.sleep(for: .milliseconds(250)) }
            guard !voice.personUsedTheMac(since: acting) else {
                return .object(["ok": .bool(false), "done": .number(Double(done)), "error": .string("the person took over: stopped before action \(index + 1)")])
            }
            do { try await run(command, on: AppControl.program, unattended: true) } catch {
                return .object(["ok": .bool(false), "done": .number(Double(done)), "error": .string("action \(index + 1): \(error.localizedDescription)")])
            }
            done += 1
        }
        return .object(["ok": .bool(true), "done": .number(Double(done))])
    }
}
