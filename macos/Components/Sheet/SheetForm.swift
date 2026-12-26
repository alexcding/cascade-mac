import SwiftUI

// A dialog's form pieces: a label above its control, a muted hint under it, a hairline-topped
// section with a title, and the dialog's own title. All in one size, the system alerts'
// (`Theme.Typography.dialogText`).
struct SheetTitle: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View { Text(text).font(Theme.Typography.dialogTitle).padding(.bottom, 16) }
}

struct SheetField<Content: View>: View {
    let label: String
    var last = false
    @ViewBuilder let content: Content

    init(_ label: String, last: Bool = false, @ViewBuilder content: () -> Content) {
        self.label = label; self.last = last; self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label).font(Theme.Typography.dialogLabel).foregroundStyle(.secondary)
            content
        }
        .padding(.bottom, last ? 0 : 14)
    }
}

struct SheetHint: View {
    let text: Text
    var isError = false
    init(_ text: String, isError: Bool = false) { self.text = Text(text); self.isError = isError }
    init(_ text: Text) { self.text = text }

    var body: some View {
        text.font(Theme.Typography.dialogText).lineSpacing(3)
            .foregroundStyle(isError ? Color.red : Color(nsColor: .tertiaryLabelColor))
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, 1)
    }
}

struct SheetSection<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) { self.title = title; self.content = content() }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Divider().padding(.bottom, 16)
            Text(title).font(Theme.Typography.dialogLabel).padding(.bottom, 12)
            content
        }
        .padding(.top, 4)
    }
}

/// .code-chip: an inline monospaced token inside a hint.
func sheetCode(_ value: String) -> Text {
    Text(value).font(Theme.Typography.dialogCode)
}
