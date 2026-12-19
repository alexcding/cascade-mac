import SwiftUI

/// The sidebar's Search, as Raycast Agents' action panel on its Threads tab: a glass card floating
/// over the window, its field with no border, chips under it for what to list, then the sections of
/// rows with a hairline between them. Return opens the highlighted row; Escape closes the panel.
struct ThreadSearchPanel: View {
    @Bindable var model: ThreadSearchViewModel
    @FocusState private var focused: Bool
    @State private var listHeight: CGFloat = 0

    static let width: CGFloat = 500
    static let radius: CGFloat = 26
    /// Room around the card for its shadow, which the card draws: a window's own shadow is taken
    /// from what it shows when it opens, before the glass is drawn, and came out a rectangle.
    static let shadowInset: CGFloat = 32
    private static let maxListHeight: CGFloat = 380

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            TextField("", text: $model.query, prompt: Text("Search sessions and chats…"))
                .textFieldStyle(.plain)
                .font(.system(size: 15))
                .focused($focused)
                .onSubmit(model.openHighlighted)
                .onKeyPress(.downArrow) { model.move(1); return .handled }
                .onKeyPress(.upArrow) { model.move(-1); return .handled }
                .onKeyPress(.tab) { cycleScope(1); return .handled }
                .onExitCommand(perform: model.cancel)
                .accessibilityIdentifier("thread-search-field")
                .padding(.horizontal, 16)
                .frame(height: 40)
            Divider().opacity(0.5)
            chips
            results
        }
        .frame(width: Self.width)
        .modifier(ThreadSearchGlass(radius: Self.radius))
        // The card takes its own clicks, gaps included; the margin's close the panel.
        .contentShape(RoundedRectangle(cornerRadius: Self.radius, style: .continuous))
        .onTapGesture {}
        .compositingGroup()
        .shadow(color: .black.opacity(0.22), radius: 20, y: 10)
        .padding(Self.shadowInset)
        .background(Color.clear.contentShape(Rectangle()).onTapGesture(perform: model.cancel))
        .defaultFocus($focused, true)
        .onAppear { focused = true }
        // Asked again by the panel once it has the keyboard and has laid the field out: asked only
        // as it appears, before its window is key, the field never took the cursor.
        .onChange(of: model.focusRequests) { focused = true }
    }

    private var chips: some View {
        HStack(spacing: 4) {
            ForEach(ThreadSearchViewModel.Scope.allCases, id: \.self) { scope in
                let selected = model.scope == scope
                Button { model.scope = scope } label: {
                    Text(scope.title)
                        .font(.system(size: 13))
                        .foregroundStyle(selected ? .primary : Theme.textSecondary)
                        .padding(.horizontal, 8)
                        .frame(height: 24)
                        .background(selected ? Color.primary.opacity(0.08) : .clear, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(.horizontal, 8)
        .padding(.top, 8)
        .padding(.bottom, 2)
    }

    private func cycleScope(_ step: Int) {
        let all = ThreadSearchViewModel.Scope.allCases
        let index = all.firstIndex(of: model.scope) ?? 0
        model.scope = all[(index + step + all.count) % all.count]
    }

    @ViewBuilder private var results: some View {
        let sections = model.sections
        if sections.isEmpty {
            Text(model.query.isEmpty ? "No sessions or chats yet" : model.searchingContent ? "Searching…" : "No results")
                .font(.system(size: 13))
                .foregroundStyle(Theme.textSecondary)
                .padding(.horizontal, 16)
                .frame(height: 52, alignment: .leading)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(sections) { section in
                            if section.id != sections.first?.id {
                                Divider().opacity(0.5).padding(.vertical, 6).padding(.horizontal, 8)
                            }
                            if let title = section.title {
                                Text(title)
                                    .font(.system(size: 12))
                                    .foregroundStyle(Theme.textSecondary)
                                    .padding(.horizontal, 8)
                                    .padding(.top, 4)
                                    .padding(.bottom, 6)
                            }
                            ForEach(section.items) { item in
                                ThreadSearchRow(item: item, snippet: model.snippet(for: item), highlighted: model.highlighted == item.id)
                                    .id(item.id)
                                    .onHover { if $0 { model.highlighted = item.id } }
                                    .onTapGesture { model.open(item.destination) }
                            }
                        }
                    }
                    .padding(8)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { listHeight = $0 }
                }
                .scrollIndicators(.never)
                .frame(height: min(max(listHeight, 1), Self.maxListHeight))
                .onChange(of: model.highlighted) { _, id in
                    if let id { proxy.scrollTo(id) }
                }
            }
        }
    }
}

private struct ThreadSearchRow: View {
    let item: ThreadSearchItem
    /// What its conversation said, with the words typed, when that is what matched.
    let snippet: String?
    let highlighted: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: item.kind == .chat ? "bubble.left" : "terminal")
                .font(.system(size: 13))
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .font(.system(size: 13))
                    .lineLimit(1)
                if let snippet {
                    Text(snippet)
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: 12)
            if !item.project.isEmpty {
                Text(item.project)
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 8)
        .frame(height: snippet == nil ? 36 : 50)
        .background(highlighted ? Color.primary.opacity(0.08) : .clear,
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("thread-search-row")
    }
}

extension ThreadSearchViewModel.Scope {
    var title: String {
        switch self {
        case .all: String(localized: "All")
        case .sessions: String(localized: "Sessions")
        case .chats: String(localized: "Chats")
        }
    }
}

/// Liquid Glass on macOS 26, the card the panel floats as; a material card before it.
private struct ThreadSearchGlass: ViewModifier {
    let radius: CGFloat
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        if #available(macOS 26, *) {
            content.clipShape(shape).glassEffect(.regular, in: shape)
        } else {
            content.background(.regularMaterial, in: shape).clipShape(shape)
                .overlay(shape.strokeBorder(Theme.border, lineWidth: 0.5))
        }
    }
}
