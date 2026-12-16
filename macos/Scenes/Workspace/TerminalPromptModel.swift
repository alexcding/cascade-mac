import Foundation
import Observation

/// What the terminal's agent asks — a tool approval, its questions, its plan — answered on a card
/// over the terminal (`TerminalPromptCard`) instead of in the CLI's own prompt. The prompt comes
/// from the CLI's hook through the backend's bridge (`agents::permission`), already in one shape
/// for every CLI (`AgentPrompt`): nothing here knows which CLI asked.
///
/// It watches the terminal's prompts only while the terminal is on screen with no chat over it;
/// the chat view watches them otherwise, and the two hand them over as one covers the other
/// (`AppViewModel.unwatchPermissions`). Handing a prompt to the terminal, or nothing watching it,
/// leaves it to the CLI's own prompt there.
@MainActor @Observable final class TerminalPromptModel {
    struct Service {
        let watch: (_ runID: String, _ watcher: PermissionWatcher) -> Void
        let unwatch: (_ runID: String, _ watcher: UUID) -> Void
        let answer: (_ id: String, _ reply: AgentPromptReply) async throws -> Void
        let pass: (_ id: String) async throws -> Void
    }

    /// The oldest prompt still waiting.
    private(set) var prompt: AgentPermissionPrompt?
    /// An answer is on its way; the card takes no other meanwhile.
    private(set) var answering = false
    private(set) var error: String?
    /// The note for the agent that a refusal carries.
    var note = ""
    /// Each question's picks, by the question's id.
    private(set) var picks: [String: Set<String>] = [:]
    /// What was written for a question instead of an option, by the question's id.
    var others: [String: String] = [:]
    private(set) var retired = false

    @ObservationIgnored private let service: Service
    @ObservationIgnored private var watchedRun: String?
    @ObservationIgnored private var watcher: UUID?

    init(service: Service) {
        self.service = service
    }

    /// Watches terminal `runID`'s prompts, or none: the terminal left the screen, a chat covers it,
    /// or it has not started. A restarted terminal runs under a new id.
    func watch(runID: String?) {
        guard !retired, runID != watchedRun else { return }
        if let old = watchedRun, let watcher { service.unwatch(old, watcher) }
        watchedRun = nil
        watcher = nil
        show(nil)
        guard let runID else { return }
        let watching = PermissionWatcher(
            show: { [weak self] prompt in self?.show(prompt) },
            // Gone to the terminal's own prompt, which is in plain view under the card.
            movedToTerminal: { [weak self] in self?.show(nil) })
        watchedRun = runID
        watcher = watching.id
        service.watch(runID, watching)
    }

    private func show(_ prompt: AgentPermissionPrompt?) {
        guard !retired else { return }
        if prompt?.id != self.prompt?.id {
            note = ""; picks = [:]; others = [:]; error = nil
        }
        self.prompt = prompt
    }

    /// The choices the card offers: one that allows is withheld from a request too long to have
    /// been shown whole, which goes to the terminal instead.
    var choices: [AgentPrompt.Choice] {
        guard let prompt else { return [] }
        return prompt.prompt.choices.filter { !$0.allows || !prompt.truncated }
    }

    var takesNote: Bool { choices.contains { $0.takesText == true } }

    // MARK: Questions

    var questions: [AgentPrompt.Question] { prompt?.prompt.questions ?? [] }

    func isPicked(_ option: AgentPrompt.Option, in question: AgentPrompt.Question) -> Bool {
        picks[question.id]?.contains(option.label) == true
    }

    /// One option of a question that takes one; any number of one that takes several.
    func toggle(_ option: AgentPrompt.Option, in question: AgentPrompt.Question) {
        guard !retired, !answering else { return }
        var picked = picks[question.id] ?? []
        if picked.contains(option.label) {
            picked.remove(option.label)
        } else {
            if !question.multiSelect { picked.removeAll(); others[question.id] = nil }
            picked.insert(option.label)
        }
        picks[question.id] = picked
    }

    /// Writing an answer of one's own replaces the pick of a question that takes one.
    func write(_ text: String, for question: AgentPrompt.Question) {
        guard !retired, !answering else { return }
        others[question.id] = text
        if !question.multiSelect, !text.isEmpty { picks[question.id] = [] }
    }

    /// Each question's answer: its picks in the options' order, then what was written.
    private var answers: [String: [String]] {
        var answers: [String: [String]] = [:]
        for question in questions {
            let picked = question.options.map(\.label).filter { picks[question.id]?.contains($0) == true }
            let written = (others[question.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let answer = picked + (written.isEmpty ? [] : [written])
            if !answer.isEmpty { answers[question.id] = answer }
        }
        return answers
    }

    /// Every question has an answer.
    var answered: Bool { !questions.isEmpty && answers.count == questions.count }

    // MARK: Answering

    func canChoose(_ choice: AgentPrompt.Choice) -> Bool {
        guard !retired, !answering, prompt != nil, choices.contains(choice) else { return false }
        return choice.id != "answer" || answered
    }

    func choose(_ choice: AgentPrompt.Choice) async {
        guard canChoose(choice), let prompt else { return }
        let note = note.trimmingCharacters(in: .whitespacesAndNewlines)
        var reply = AgentPromptReply(choice: choice.id)
        if choice.takesText == true, !note.isEmpty { reply.text = note }
        if choice.id == "answer" { reply.answers = answers }
        await send(prompt.id) { try await self.service.answer(prompt.id, reply) }
    }

    /// Leaves the prompt to the CLI's own, in the terminal under the card.
    func handToTerminal() async {
        guard !retired, !answering, let prompt else { return }
        await send(prompt.id) { try await self.service.pass(prompt.id) }
    }

    private func send(_ id: String, _ operation: () async throws -> Void) async {
        answering = true
        defer { answering = false }
        do {
            try await operation()
        } catch {
            // Answered meanwhile in the terminal, or the hook stopped waiting: the backend's word
            // that it ended takes the card away; anything else is said on it.
            guard !retired, prompt?.id == id else { return }
            self.error = error.localizedDescription
        }
    }

    func retire() {
        guard !retired else { return }
        watch(runID: nil)
        retired = true
    }
}
