import SwiftUI

/// A folder on a paired Mac, chosen for a new project there: a double-click opens one, and Choose takes
/// the one selected, or the one shown.
struct RemoteFolderBrowserView: View {
    @Bindable var model: RemoteFolderBrowser
    let finish: (String?) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetTitle(String(localized: "Choose a Folder on \(model.macName)"))
            HStack(spacing: 8) {
                Button { Task { await model.up() } } label: { Image(systemName: "chevron.up") }
                    .controlSize(.small)
                    .disabled(model.shown?.parent == nil || model.loading)
                    .help("Enclosing Folder").accessibilityLabel("Enclosing Folder")
                Text(verbatim: model.shown?.path ?? "").lineLimit(1).truncationMode(.head)
                Spacer(minLength: 0)
                if model.loading { ProgressView().controlSize(.small) }
            }
            .padding(.bottom, 8)
            List(model.shown?.folders ?? [], id: \.self, selection: $model.selected) { name in
                Label { Text(verbatim: name) } icon: { ProjectSymbol(symbol: ProjectDraft.defaultIcon, size: 14) }
            }
            .contextMenu(forSelectionType: String.self) { _ in } primaryAction: { names in
                if let name = names.first { Task { await model.enter(name) } }
            }
            .accessibilityIdentifier("remote-folders")
            .frame(height: 260)
            .disabled(model.loading)
            if let error = model.error { SheetHint(error, isError: true).padding(.top, 8) }
            HStack(spacing: 8) {
                Spacer()
                Button("Cancel", role: .cancel) { finish(nil) }.keyboardShortcut(.cancelAction)
                Button("Choose") { finish(model.chosen) }
                    .keyboardShortcut(.defaultAction).disabled(model.chosen == nil || model.loading)
            }
            .controlSize(.large)
            .padding(.top, 20)
        }
        .padding(24).frame(width: 440)
        .task { await model.start() }
    }
}
