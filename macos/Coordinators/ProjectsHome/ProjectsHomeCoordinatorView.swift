import SwiftUI

/// Hosts Projects, one page whose tabs sit at its top (`Destination.windowToolbar` titles it).
struct ProjectsHomeCoordinatorView: View {
    @Bindable var coordinator: ProjectsHomeCoordinator

    var body: some View {
        coordinator.root.view()
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
