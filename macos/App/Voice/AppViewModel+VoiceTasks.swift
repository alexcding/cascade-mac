import Foundation

/// What voice control's tasks wait on, from the events the app already hears: a session's agent
/// ending its turn or asking to run a tool, and a line of Activity. Each is read further — a
/// terminal's last lines — only when a task waits on its kind, so nothing is spent while no task
/// is open. A Run's end is watched by `VoiceControl` itself, through `voiceRuns`.
extension AppViewModel {
    /// Lines of a terminal's screen sent with what its agent did, the last ones.
    private static let terminalLines = 40

    func receiveVoiceTasks(_ event: ServerEvent) {
        // The task changes of a turn whose actions were answered early.
        if event.type == "voice-tasks" {
            guard let args = event.args, let data = try? JSONEncoder().encode(args),
                  let late = try? JSONDecoder().decode(VoiceLate.self, from: data) else { return }
            voice.receiveLate(late)
            return
        }
        if event.type == "chat-thread", let id = event.threadId, let events = event.events {
            receiveChatTurns(threadID: id, events: events)
            return
        }
        guard voice.enabled, !voice.tasks.isEmpty else { return }
        if event.type == "activity", let activity = event.event, voice.tasks.waits(on: .activity) {
            let notice = activity.message
            voice.wake(VoiceWake(kind: .activity, text: "Activity: \(notice.title)\(notice.body.isEmpty ? "" : " — \(notice.body)")"))
            return
        }
        let kind: VoiceWakeKind
        switch event.type {
        case "agent-turn-done": kind = .agentFinished
        case "agent-permission": kind = .agentPermission
        default: return
        }
        // Only the session's own CLI, as the app's turn tracking goes: a run nested in one of its
        // tools inherits the terminal's run id.
        guard voice.tasks.waits(on: kind), let runID = event.runId,
              let terminal = terminals.values.first(where: { $0.termID == runID }),
              let session = sessions.first(where: { $0.id == terminal.pairKey }), event.cli == nil || event.cli == session.cli else { return }
        var what: String
        if kind == .agentPermission {
            let request = event.request
            what = "The agent of session \(session.label) (\(session.id)) asks to run a tool"
            if let request { what += ": \(request.tool)\(request.detail.isEmpty ? "" : " — \(request.detail)")\(request.reason.isEmpty ? "" : " (\(request.reason))")" }
            what += ". It waits for an answer in its terminal."
        } else {
            what = "The agent of session \(session.label) (\(session.id)) ended its turn and waits at its prompt."
        }
        Task { [weak self] in
            guard let self else { return }
            // What the agent last said or asks, as its terminal shows it.
            if let screen = await terminal.viewportText() {
                let lines = screen.split(separator: "\n", omittingEmptySubsequences: false)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .reduce(into: [String]()) { kept, line in if !(line.isEmpty && kept.last?.isEmpty != false) { kept.append(line) } }
                    .suffix(Self.terminalLines)
                if !lines.isEmpty { what += "\nIts terminal's last lines:\n" + lines.joined(separator: "\n") }
            }
            voice.wake(VoiceWake(kind: kind, session: session.id, text: what))
        }
    }
}

extension AppViewModel {
    /// Characters of a chat agent's last message sent with its wake.
    private static let chatMessageLength = 2000

    /// A chat's agent starting and ending its turns, from its `thread.session-set` events. Which
    /// chats are in a turn is followed always (a set of ids); a turn's end is read further only
    /// when a task waits on an agent. Its wake carries the chat's name, whether it is on screen,
    /// and what the agent last said; a turn the person stopped says so, and the task is closed.
    func receiveChatTurns(threadID: String, events: [JSONValue]) {
        for event in events where event["type"]?.string == "thread.session-set" {
            guard let status = event["payload"]?["session"]?["status"]?.string else { continue }
            if status == "running" || status == "starting" {
                voice.tasks.chatsInTurn.insert(threadID)
                continue
            }
            guard voice.tasks.chatsInTurn.remove(threadID) != nil, voice.enabled,
                  voice.tasks.waits(on: .agentFinished) else { continue }
            // Stopped by the person, not by a task (a task's actions run guarded, and a moment after).
            let stoppedByYou = (status == "interrupted" || status == "stopped") && !VoiceGuard.actingUnattended
            let name = chats.shell(threadID)?.title ?? String(localized: "a chat")
            let place = selection == .chat(threadID) ? "on screen" : "not on screen: press its row in the sidebar first, with more true"
            if stoppedByYou {
                voice.wake(VoiceWake(kind: .agentFinished, text: "Chat “\(name)” (\(place)): the person stopped its agent themselves. A task working in this chat is theirs again: close it with done and do nothing more for it."))
                continue
            }
            Task { [weak self] in
                let said = await self?.lastAgentMessage(threadID: threadID) ?? ""
                guard let self, voice.enabled else { return }
                voice.wake(VoiceWake(kind: .agentFinished, text: "Chat “\(name)” (\(place)): its agent finished its turn (\(status))."
                    + (said.isEmpty ? "" : " What it said last:\n\(said)")))
            }
        }
    }

    /// The last thing the chat's agent said, its end when it is long.
    private func lastAgentMessage(threadID: String) async -> String {
        guard let chatService,
              let snapshot = try? await chatService.rpc("orchestration.getThreadDetailSnapshot", params: ["threadId": .string(threadID)]),
              let messages = snapshot["thread"]?["messages"]?.array,
              let text = messages.last(where: { $0["role"]?.string == "assistant" })?["text"]?.string else { return "" }
        return text.count > Self.chatMessageLength ? "…" + String(text.suffix(Self.chatMessageLength)) : text
    }
}

/// The rest of a turn whose actions were answered early: what was heard and understood, and the
/// tasks it changed.
struct VoiceLate: Decodable {
    let listeningID: UUID
    var tasks: [VoiceTaskChange] = []
    var heard = ""
    var understood = ""

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        listeningID = try container.decode(UUID.self, forKey: .listeningID)
        tasks = (try? container.decode([VoiceTaskChange].self, forKey: .tasks)) ?? []
        heard = (try? container.decode(String.self, forKey: .heard)) ?? ""
        understood = (try? container.decode(String.self, forKey: .understood)) ?? ""
    }
    private enum CodingKeys: String, CodingKey { case listeningID = "listening_id", tasks, heard, understood }
}
