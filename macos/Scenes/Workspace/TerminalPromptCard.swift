import SwiftUI

/// The card over a session's terminal that answers what its agent asks (`TerminalPromptModel`):
/// a tool approval with what it would run or change, the agent's questions, or its plan. It floats
/// at the foot of the terminal rather than taking a row, which would resize the terminal and
/// reflow the agent's screen. "Answer in Terminal" leaves the prompt to the CLI's own.
struct TerminalPromptCard: View {
    @Bindable var model: TerminalPromptModel
    /// The agent, by name, as the card speaks of it.
    let agentName: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let column: CGFloat = 680

    var body: some View {
        ZStack {
            if let prompt = model.prompt {
                card(prompt)
                    .id(prompt.id)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .animation(.easeOut(duration: 0.2), value: model.prompt?.id)
        .padding(.horizontal, 16)
        .padding(.bottom, 16)
    }

    private func card(_ prompt: AgentPermissionPrompt) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            header(prompt)
            if !prompt.reason.isEmpty {
                Text(prompt.reason).italic().foregroundStyle(Theme.textSecondary).textSelection(.enabled)
            }
            switch prompt.prompt.kind {
            case "question": questions
            case "plan": plan(prompt.prompt.plan ?? "")
            default: request(prompt)
            }
            if prompt.truncated {
                Label(String(localized: "Too long to show whole here. Answer it in the terminal to see all of it."),
                      systemImage: "exclamationmark.triangle")
                    .foregroundStyle(Theme.warn)
            }
            if model.takesNote {
                TextField(String(localized: "Tell \(agentName) what to do instead (optional)"), text: $model.note, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(1...4)
                    .accessibilityIdentifier("terminal-prompt-note")
            }
            if let error = model.error {
                Text(error).font(.caption).foregroundStyle(Theme.danger)
            }
            footer(prompt)
        }
        .font(.system(size: 13))
        .padding(14)
        .frame(maxWidth: Self.column, alignment: .leading)
        .background(Theme.paneBackground, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.border, lineWidth: Theme.Size.hairline))
        .shadow(color: .black.opacity(0.2), radius: 16, y: 6)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("terminal-prompt")
    }

    private func header(_ prompt: AgentPermissionPrompt) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title(prompt)).font(.system(size: 14, weight: .semibold))
            Spacer(minLength: 12)
            Button(String(localized: "Answer in Terminal")) { Task { await model.handToTerminal() } }
                .buttonStyle(.link)
                .disabled(model.answering)
                .help(String(localized: "Leave this to \(agentName)'s own prompt in the terminal"))
                .accessibilityIdentifier("terminal-prompt-terminal")
        }
    }

    private func title(_ prompt: AgentPermissionPrompt) -> String {
        switch prompt.prompt.kind {
        case "question": return String(localized: "\(agentName) asks")
        case "plan": return String(localized: "Go ahead with this plan?")
        default:
            switch prompt.kind {
            case "run": return String(localized: "Run this command?")
            case "edit", "patch", "create": return String(localized: "Make this change?")
            case "read", "search": return String(localized: "Read this?")
            case "fetch", "web": return String(localized: "Go to the web?")
            default: return String(localized: "Use \(prompt.tool)?")
            }
        }
    }

    // MARK: What is asked

    @ViewBuilder private func request(_ prompt: AgentPermissionPrompt) -> some View {
        if prompt.old != nil || prompt.new != nil {
            Text(prompt.detail).font(.system(size: 12, design: .monospaced)).foregroundStyle(Theme.textSecondary)
                .lineLimit(1).truncationMode(.middle)
            scrolled(maxHeight: 220) {
                VStack(alignment: .leading, spacing: 0) {
                    if let old = prompt.old, !old.isEmpty { side(old, mark: "−", background: Theme.dangerBackground) }
                    if let new = prompt.new, !new.isEmpty { side(new, mark: "+", background: Theme.successBackground) }
                }
            }
        } else if !prompt.detail.isEmpty {
            scrolled(maxHeight: 180) {
                Text(prompt.detail).font(.system(size: 12, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading).padding(8)
            }
        }
    }

    private func side(_ text: String, mark: String, background: Color) -> some View {
        Text(text.split(separator: "\n", omittingEmptySubsequences: false).map { "\(mark) \($0)" }.joined(separator: "\n"))
            .font(.system(size: 12, design: .monospaced))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(background)
    }

    private func plan(_ text: String) -> some View {
        scrolled(maxHeight: 300) {
            Text((try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
                 ?? AttributedString(text))
                .frame(maxWidth: .infinity, alignment: .leading).padding(8)
        }
    }

    private func scrolled(maxHeight: CGFloat, @ViewBuilder _ content: () -> some View) -> some View {
        ScrollView { content().textSelection(.enabled) }
            .frame(maxHeight: maxHeight)
            .fixedSize(horizontal: false, vertical: true)
            .background(Theme.fieldBackground, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Theme.border, lineWidth: Theme.Size.hairline))
    }

    private var questions: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                ForEach(model.questions) { question in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(question.header.uppercased()).font(.caption.weight(.semibold)).foregroundStyle(Theme.textTertiary)
                        Text(question.question).fontWeight(.medium)
                        ForEach(question.options, id: \.self) { option in
                            optionRow(option, in: question)
                        }
                        TextField(String(localized: "Something else"), text: Binding(
                            get: { model.others[question.id] ?? "" },
                            set: { model.write($0, for: question) }))
                            .textFieldStyle(.roundedBorder)
                    }
                }
            }
        }
        .frame(maxHeight: 360)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func optionRow(_ option: AgentPrompt.Option, in question: AgentPrompt.Question) -> some View {
        let picked = model.isPicked(option, in: question)
        let symbol = question.multiSelect ? (picked ? "checkmark.square.fill" : "square") : (picked ? "largecircle.fill.circle" : "circle")
        return Button { model.toggle(option, in: question) } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: symbol).foregroundStyle(picked ? Theme.accent : Theme.textTertiary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(option.label)
                    if !option.description.isEmpty {
                        Text(option.description).font(.caption).foregroundStyle(Theme.textSecondary)
                    }
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(picked ? .isSelected : [])
    }

    // MARK: Answers

    private func footer(_ prompt: AgentPermissionPrompt) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                ForEach(model.choices.reversed()) { choice in
                    let button = Button(label(choice, kind: prompt.prompt.kind)) { Task { await model.choose(choice) } }
                        .disabled(!model.canChoose(choice))
                        .accessibilityIdentifier("terminal-prompt-\(choice.id)")
                    if choice.id == model.choices.first(where: \.allows)?.id {
                        button.buttonStyle(.borderedProminent)
                    } else {
                        button.buttonStyle(.bordered)
                    }
                }
            }
            // All of it, never cut: a rule kept for good must not be granted unseen.
            if let kept = model.choices.first(where: { $0.id == "allow-always" })?.detail {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Don't ask again keeps:").fontWeight(.medium)
                    ScrollView {
                        Text(kept).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                    }
                    .frame(maxHeight: 96)
                    .fixedSize(horizontal: false, vertical: true)
                }
                .font(.caption).foregroundStyle(Theme.textSecondary)
            }
        }
    }

    private func label(_ choice: AgentPrompt.Choice, kind: String) -> String {
        switch (choice.id, kind) {
        case ("answer", _): String(localized: "Submit")
        case ("allow-edits", _): String(localized: "Yes, and accept edits")
        case ("allow-always", _): String(localized: "Yes, and don't ask again")
        case ("allow", "plan"): String(localized: "Yes, approve each edit")
        case ("allow", _): String(localized: "Yes")
        case ("deny", "plan"): String(localized: "Keep Planning")
        case ("deny", "question"): String(localized: "Skip")
        case ("deny", _): String(localized: "No")
        default: choice.allows ? String(localized: "Yes") : String(localized: "No")
        }
    }
}
