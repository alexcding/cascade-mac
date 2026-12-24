import SwiftUI

/// Placeholder screens for sidebar selections whose workspace is not active yet. They read
/// live state from the root model so titles stay current, and own their own
/// insets like every other screen; their title is in the toolbar (`Destination.windowToolbar`).

struct RootTerminalPlaceholderView: View {
    let model: RootViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Open an interactive shell.").foregroundStyle(.secondary)
            Button("Open native terminal", systemImage: "terminal", action: model.openTerminal)
                .buttonStyle(.borderedProminent)
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

struct RootSessionPlaceholderView: View {
    let id: String
    let model: RootViewModel

    var body: some View {
        if let session = model.session(id) {
            VStack(alignment: .leading, spacing: 16) {
                Text(session.title).font(.headline)
                LabeledContent("Worktree", value: session.worktree)
                LabeledContent("Branch", value: session.branch)
                HStack {
                    Button("Open Terminal", systemImage: "terminal", action: model.openTerminal)
                        .buttonStyle(.borderedProminent)
                }
            }.textSelection(.enabled)
            .padding(28)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else {
            Text("Session is not available.").foregroundStyle(.secondary)
                .padding(28)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }
}
