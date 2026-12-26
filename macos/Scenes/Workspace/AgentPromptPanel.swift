import SwiftUI

/// Whose agent asks, and takes the answer.
@MainActor protocol ChatAsking: AnyObject {
    var agentName: String { get }
    var permission: AgentPermissionPrompt? { get }
    /// Its agent runs in a terminal, which asks there what is passed on.
    var hasTerminal: Bool { get }
    /// `accept`, `acceptForSession` or `decline`.
    func decide(_ prompt: AgentPermissionPrompt, _ decision: String) async throws
    func reply(to prompt: AgentPermissionPrompt, answers: [String: [String]]) async throws
    /// What did not go through, over the box until it is dismissed.
    var error: String? { get }
    func dismissError()
}

/// What the agent asks before it goes on, on the message box's own glass and in its place: a tool to allow or not, or its
/// questions, one at a time. What is too long to show whole, and a plan, are approved in the terminal, which shows it all.
struct AgentPromptPanel: View {
    let prompt: AgentPermissionPrompt
    let session: any ChatAsking
    @State private var at = 0
    @State private var picked: [String: Set<String>] = [:]
    @State private var written: [String: String] = [:]
    @State private var answering = false
    @State private var error: String?
    @State private var detailHeight: CGFloat = 34
    @FocusState private var writing: Bool

    private var questions: [AgentPrompt.Question] { prompt.prompt.kind == "question" ? prompt.prompt.questions ?? [] : [] }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if questions.indices.contains(at) { ask(questions[at]) } else { approval }
            if let error { Text(error).font(.system(size: 12)).foregroundStyle(Theme.warn).padding(.horizontal, 10) }
        }
        .padding(.top, 14).padding([.horizontal, .bottom], ComposerMetrics.inset)
        .background { ComposerGlass() }
        .disabled(answering)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("agent-prompt")
    }

    private func answer(_ body: @escaping () async throws -> Void) {
        answering = true
        error = nil
        Task {
            do { try await body() } catch { self.error = error.localizedDescription }
            answering = false
        }
    }

    // MARK: A tool

    /// The page's "Always allow" too is offered only where it lasts for this session alone.
    private var lasts: Bool { prompt.prompt.kind == "approval" && prompt.prompt.choices.contains { $0.allows && $0.sessionOnly == true } }
    private var whole: Bool { !prompt.truncated && prompt.prompt.kind != "plan" }

    private var approval: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(prompt.prompt.kind == "plan" ? String(localized: "\(session.agentName) has a plan to approve") : String(localized: "\(session.agentName) wants to use \(prompt.tool)"))
                    .font(.system(size: 14, weight: .semibold))
                if !prompt.reason.isEmpty { Text(prompt.reason).font(.system(size: 12)).foregroundStyle(.secondary) }
            }
            .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 10)
            if !shown.isEmpty {
                ScrollView { detail.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { detailHeight = $0 } }
                    .frame(height: min(detailHeight, 220)).scrollBounceBehavior(.basedOnSize)
                .background(Theme.composerFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            if !whole, !session.hasTerminal {
                Text(String(localized: "It is too long to show whole, so it cannot be allowed here."))
                    .font(.system(size: 12)).foregroundStyle(Theme.warn).fixedSize(horizontal: false, vertical: true).padding(.horizontal, 10)
            }
            HStack(spacing: 8) {
                if !whole, session.hasTerminal { Button(String(localized: "Open Terminal")) { answer { try await session.decide(prompt, "accept") } } }
                Spacer(minLength: 0)
                Button(String(localized: "Decline")) { answer { try await session.decide(prompt, "decline") } }
                    .accessibilityIdentifier("agent-prompt-decline")
                if whole {
                    if lasts {
                        Button(String(localized: "Always allow this session")) { answer { try await session.decide(prompt, "acceptForSession") } }
                    }
                    Button(String(localized: "Allow")) { answer { try await session.decide(prompt, "accept") } }
                        .buttonStyle(.borderedProminent).accessibilityIdentifier("agent-prompt-allow")
                }
            }
            .controlSize(.large)
        }
    }

    /// What is asked for: a plan's text, a change's two sides, else the command or the file.
    private var shown: String {
        if let plan = prompt.prompt.plan { return plan }
        let sides = [prompt.old.map { Self.marked($0, "-") }, prompt.new.map { Self.marked($0, "+") }].compactMap(\.self)
        return ([prompt.detail] + sides).filter { !$0.isEmpty }.joined(separator: "\n")
    }
    private static func marked(_ text: String, _ mark: String) -> String {
        text.isEmpty ? "" : text.split(separator: "\n", omittingEmptySubsequences: false).map { "\(mark) \($0)" }.joined(separator: "\n")
    }
    private var detail: some View {
        Text(shown).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading).padding(10)
    }

    // MARK: Questions

    private func ask(_ question: AgentPrompt.Question) -> some View {
        let own = Binding(get: { written[question.id] ?? "" }, set: { text in
            written[question.id] = text
            // One answer: the words, or the choice.
            if !question.multiSelect, !text.isEmpty { picked[question.id] = nil }
        })
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    if !question.header.isEmpty { Text(question.header).font(.system(size: 12)).foregroundStyle(.secondary) }
                    Text(question.question).font(.system(size: 14, weight: .semibold))
                }
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                if questions.count > 1 { Text(verbatim: "\(at + 1)/\(questions.count)").font(.system(size: 12)).monospacedDigit().foregroundStyle(.secondary) }
            }
            .padding(.horizontal, 10)
            VStack(spacing: 1) {
                ForEach(question.options, id: \.self) { option in
                    PromptOptionRow(option: option, picked: picked[question.id]?.contains(option.label) == true, many: question.multiSelect) { pick(option.label, of: question) }
                }
            }
            TextField(String(localized: "Your own answer"), text: own, axis: .vertical)
                .textFieldStyle(.plain).font(.system(size: 14)).lineLimit(1...5).focused($writing)
                .onSubmit { go(on: question) }
                .padding(.horizontal, 10).padding(.vertical, 8)
                .background(Theme.composerFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .accessibilityIdentifier("agent-prompt-text")
            HStack(spacing: 8) {
                Button(String(localized: "Cancel")) { answer { try await session.reply(to: prompt, answers: [:]) } }
                Spacer(minLength: 0)
                if at > 0 { Button(String(localized: "Back")) { at -= 1 } }
                Button(at + 1 < questions.count ? String(localized: "Continue") : String(localized: "Send")) { go(on: question) }
                    .buttonStyle(.borderedProminent).disabled(said(question).isEmpty).accessibilityIdentifier("agent-prompt-send")
            }
            .controlSize(.large)
        }
    }

    private func pick(_ label: String, of question: AgentPrompt.Question) {
        if question.multiSelect {
            picked[question.id, default: []].formSymmetricDifference([label])
        } else {
            picked[question.id] = [label]
            written[question.id] = nil
        }
    }

    /// The picks in the order they were offered, then what was written.
    private func said(_ question: AgentPrompt.Question) -> [String] {
        let picks = question.options.map(\.label).filter { picked[question.id]?.contains($0) == true }
        let own = (written[question.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return picks + (own.isEmpty ? [] : [own])
    }

    private func go(on question: AgentPrompt.Question) {
        guard !said(question).isEmpty else { return }
        guard at + 1 == questions.count else { at += 1; return }
        let answers = Dictionary(questions.map { ($0.id, said($0)) }) { first, _ in first }
        answer { try await session.reply(to: prompt, answers: answers) }
    }
}

private struct PromptOptionRow: View {
    let option: AgentPrompt.Option
    let picked: Bool
    let many: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: many ? (picked ? "checkmark.square.fill" : "square") : (picked ? "largecircle.fill.circle" : "circle"))
                    .font(.system(size: 13)).foregroundStyle(picked ? Theme.accent : .secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(option.label).font(.system(size: 14))
                    if !option.description.isEmpty { Text(option.description).font(.system(size: 12)).foregroundStyle(.secondary) }
                }
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(picked ? Theme.accent.opacity(0.18) : hovering ? Theme.composerFill : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(picked ? .isSelected : [])
    }
}
