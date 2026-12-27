import SwiftUI

struct ChatCoordinatorView: View {
    @Bindable var coordinator: ChatCoordinator

    var body: some View {
        coordinator.root.view()
    }
}

/// The chat selected, once it is drawn: until then the one before it stays, so a switch shows no empty page between the two.
struct ChatStage: View {
    let coordinator: ChatCoordinator
    /// The one last seen drawn.
    @State private var shown: ChatCoordinator?

    private struct Arrival: Equatable { let chat: ObjectIdentifier, drawn: Bool }

    var body: some View {
        let leaving = shown.flatMap { $0 !== coordinator && !$0.retired ? $0 : nil }
        let live = coordinator.model.live
        ZStack {
            // The one leaving is always first, so neither view is moved, which would take it off the screen.
            ForEach((leaving.map { [$0] } ?? []) + [coordinator], id: \.destination) { chat in
                let waits = leaving != nil && chat === coordinator
                ChatCoordinatorView(coordinator: chat)
                    .opacity(waits ? 0 : 1).allowsHitTesting(chat === coordinator).accessibilityHidden(chat !== coordinator)
            }
        }
        .onChange(of: Arrival(chat: ObjectIdentifier(coordinator), drawn: live.chat.inSight || live.error != nil), initial: true) { _, now in
            if now.drawn { shown = coordinator }
        }
        // One that is long in coming is waited for on its own page.
        .task(id: ObjectIdentifier(coordinator)) {
            try? await Task.sleep(for: .milliseconds(400))
            if !Task.isCancelled { shown = coordinator }
        }
    }
}
