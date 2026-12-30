import SwiftUI

/// What the agent asks before it goes on, in the message box's place: a tool or a plan to allow or not, or its questions, one
/// at a time. What could not be sent whole is allowed on the Mac, which shows it all.
struct AgentAskCard: View {
    let ask: AgentAsk
    let agent: String
    /// An answer is on its way.
    let busy: Bool
    let error: String?
    let answer: (AgentPromptReply) -> Void

    @State private var at = 0
    @State private var picked: [String: Set<String>] = [:]
    @State private var written: [String: String] = [:]
    @ScaledMetric(relativeTo: .footnote) private var tallest: CGFloat = 220

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if ask.questions.indices.contains(at) { question(ask.questions[at]) } else { approval }
            if let error { Text(error).font(.footnote).foregroundStyle(.secondary) }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .disabled(busy).opacity(busy ? 0.6 : 1)
        .glassEffect(.regular, in: .rect(cornerRadius: 27))
        .padding(.horizontal, 12).padding(.vertical, 6)
        .accessibilityElement(children: .contain)
        .onAppear { AccessibilityNotification.Announcement("\(agent) is asking something").post() }
    }

    // MARK: A tool or a plan

    @ViewBuilder private var approval: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(ask.kind == "plan" ? "\(agent) has a plan to approve" : "\(agent) wants to use \(ask.request.tool)").font(.headline)
            if !ask.request.reason.isEmpty { Text(ask.request.reason).font(.subheadline).foregroundStyle(.secondary) }
        }
        if !ask.shown.isEmpty {
            ViewThatFits(in: .vertical) {
                detail
                ScrollView { detail }.scrollIndicators(.visible)
            }
            .frame(maxHeight: tallest)
            .fixedSize(horizontal: false, vertical: true)
            .background(Color(uiColor: .tertiarySystemFill), in: .rect(cornerRadius: 14))
        }
        if !ask.whole {
            Text(ask.chat == nil ? "It is too long to show whole. Allow it on your Mac." : "It is too long to show whole, so it cannot be allowed.").font(.footnote).foregroundStyle(.secondary)
        }
        if ask.whole, let lasting = ask.lasting { plain("Always Allow This Session") { answer(.init(choice: lasting.id)) } }
        HStack(spacing: 8) {
            plain("Decline") { answer(.init(choice: "deny")) }
            if ask.whole { prominent("Allow") { answer(.init(choice: "allow")) } }
        }
    }

    private var detail: some View {
        Text(ask.shown).font(ask.kind == "plan" ? .callout : .footnote.monospaced()).textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading).padding(12)
    }

    // MARK: Questions

    @ViewBuilder private func question(_ question: AgentPrompt.Question) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 4) {
                if !question.header.isEmpty { Text(question.header).font(.footnote).foregroundStyle(.secondary) }
                Text(question.question).font(.headline).padding(.bottom, 4)
                ForEach(question.options, id: \.self) { option(_: $0, of: question) }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: tallest * 1.5).fixedSize(horizontal: false, vertical: true).scrollBounceBehavior(.basedOnSize)
        TextField("Something else", text: Binding { written[question.id] ?? "" } set: { text in
            written[question.id] = text
            // One answer: the words, or the choice.
            if !question.multiSelect, !text.isEmpty { picked[question.id] = nil }
        }, axis: .vertical)
        .lineLimit(1...4).padding(12).background(Color(uiColor: .tertiarySystemFill), in: .rect(cornerRadius: 14))
        HStack(spacing: 8) {
            if at > 0 { plain("Back") { at -= 1 } } else { plain("Decline") { answer(.init(choice: "deny")) } }
            prominent(at + 1 < ask.questions.count ? "Continue" : "Send", ready: !said(question).isEmpty) { next() }
        }
    }

    private func option(_ option: AgentPrompt.Option, of question: AgentPrompt.Question) -> some View {
        let chosen = picked[question.id]?.contains(option.label) == true
        let symbol = question.multiSelect ? (chosen ? "checkmark.square.fill" : "square") : (chosen ? "largecircle.fill.circle" : "circle")
        return Button { pick(option.label, of: question) } label: {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: symbol).foregroundStyle(chosen ? .primary : .secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(option.label)
                    if !option.description.isEmpty { Text(option.description).font(.footnote).foregroundStyle(.secondary) }
                }
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(.rect)
        }
        .buttonStyle(.plain).accessibilityAddTraits(chosen ? .isSelected : [])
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
        let own = (written[question.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return question.options.map(\.label).filter { picked[question.id]?.contains($0) == true } + (own.isEmpty ? [] : [own])
    }

    private func next() {
        guard at + 1 == ask.questions.count else { at += 1; return }
        answer(.init(choice: "answer", answers: Dictionary(ask.questions.map { ($0.id, said($0)) }) { first, _ in first }))
    }

    // MARK: Buttons

    private func plain(_ title: LocalizedStringKey, press: @escaping () -> Void) -> some View {
        Button(action: press) { face(title).background(Color(uiColor: .tertiarySystemFill), in: .capsule) }.buttonStyle(.plain)
    }
    private func prominent(_ title: LocalizedStringKey, ready: Bool = true, press: @escaping () -> Void) -> some View {
        Button(action: press) {
            face(title).foregroundStyle(Color(uiColor: .systemBackground)).background(Color.composerButton.opacity(ready ? 1 : 0.35), in: .capsule)
        }.buttonStyle(.plain).disabled(!ready)
    }
    private func face(_ title: LocalizedStringKey) -> some View {
        Text(title).font(.body.weight(.medium)).multilineTextAlignment(.center).padding(.horizontal, 12).padding(.vertical, 6)
            .frame(maxWidth: .infinity, minHeight: 48).contentShape(.capsule)
    }
}
