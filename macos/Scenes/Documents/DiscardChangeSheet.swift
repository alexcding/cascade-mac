import SwiftUI

struct DiscardChangeSheet: View {
    let model: GitChangesActions
    let proposal: DiscardProposal
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(String(localized: "Discard this change block?")).font(Theme.Typography.dialogTitle)
            Text(proposal.path).fontWeight(.medium).textSelection(.enabled)
            Text(String(localized: "This rewrites the selected block on disk and cannot be undone. Other change blocks remain."))
            ScrollView([.horizontal, .vertical]) {
                Text(proposal.patch).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(10)
            }.frame(height: 240).background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
            if let error = model.error { Text(error).foregroundStyle(.orange).textSelection(.enabled) }
            HStack {
                Button(String(localized: "Cancel"), role: .cancel, action: model.cancelDiscard).keyboardShortcut(.cancelAction).disabled(model.busy)
                Spacer()
                if model.busy { ProgressView().controlSize(.small) }
                Button(String(localized: "Discard Block"), role: .destructive) { Task { await model.confirmDiscard() } }.disabled(model.busy)
            }
        }.padding(24).frame(width: 620)
        .interactiveDismissDisabled(model.busy)
    }
}
