import AppKit
import SwiftUI

/// A glass card at the top right of a session's chat: its worktree in the IDE, Run, its changes and its pull
/// request, the last two opened in the pane. It stands in the margin beside the conversation, and is not there
/// when the margin has no room for it (`fits`).
struct SessionQuickMenu: View {
    let model: SessionWorkspaceViewModel

    static let width: CGFloat = 204
    /// Its Run and Stop, which only a person or their spoken phrase may press (`AppControl.runsBuild`).
    static let buildIdentifiers: Set<String> = ["session-quick-run", "session-quick-stop"]
    /// Clear of the conversation's scroll bar, and of the conversation.
    static let trailing: CGFloat = 18, gap: CGFloat = 8

    /// Whether a chat this wide has room for the card beside the conversation, which stands in its middle.
    static func fits(_ chat: CGFloat) -> Bool {
        (chat - ComposerMetrics.width) / 2 >= width + trailing + gap
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if model.editorLabel != nil || model.showsBuildActions {
                launch
                rule
            }
            work
        }
        .padding(6)
        .frame(width: Self.width)
        .contentShape(shape)
        .glassEffect(.sheet, in: shape)
        .overlay { GlassRim(shape: shape) }
        .background { GlassShadow(shape: shape) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("session-quick-menu")
    }

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 18, style: .continuous) }
    private var rule: some View { Divider().padding(.horizontal, 8).padding(.vertical, 5) }

    @ViewBuilder private var launch: some View {
        if let title = model.editorLabel {
            QuickRow(id: "editor", title: title, symbol: "arrow.up.forward.app", action: model.openEditor)
                .disabled(!model.canOpenExternal)
        }
        if model.showsBuildActions {
            if model.build?.running == true {
                QuickRow(id: "stop", title: String(localized: "Stop"), symbol: "stop.fill") { Task { await model.stopBuild() } }
            } else {
                QuickRow(id: "run", title: String(localized: "Run \(model.runScheme)"), symbol: "play.fill", action: model.run)
                    .disabled(!model.canRun || model.build?.starting == true || model.build?.preparing == true)
            }
        }
    }

    @ViewBuilder private var work: some View {
        QuickRow(id: "changes", title: String(localized: "Changes"), symbol: WorkspaceTool.changes.symbol) { model.openChanges() }
            .disabled(!model.canShowChanges)
        if let number = model.pullRequestNumber {
            QuickRow(id: "pull-request", title: String(localized: "Pull Request"), symbol: "arrow.triangle.pull", detail: number,
                     action: model.openPullRequest)
        }
    }
}

/// One line of the card: a symbol and a name, on a soft fill under the pointer.
private struct QuickRow: View {
    let id: String
    let title: String
    let symbol: String
    var detail: String? = nil
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol).font(.system(size: 12)).foregroundStyle(Theme.textSecondary).frame(width: 18)
                Text(title).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                if let detail { Text(detail).foregroundStyle(Theme.textSecondary).lineLimit(1).fixedSize() }
            }
            .font(.system(size: 13))
            .padding(.horizontal, 8).frame(height: 28)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(hovering && enabled ? Theme.composerFill : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(enabled ? 1 : 0.5)
        .onHover { hovering = $0 }
        .help(title)
        .accessibilityIdentifier("session-quick-\(id)")
    }
}
