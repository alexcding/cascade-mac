import Foundation

/// Navigation coordination, record-ios style. A coordinator owns a `root` destination and
/// handles the `Action`s its view models and child coordinators emit, forwarding what it does
/// not own.
///
/// Conforming types are `@MainActor`: navigation state mutates on the main thread only.
@MainActor
protocol Coordinatable: HashableObject, Identifiable {
    /// What the coordinator shows. For scene-style coordinators, assigning `root` switches the
    /// visible scene.
    var root: Destination { get set }

    /// Handles an action from a view model or child coordinator, or forwards it up.
    func handle(_ action: Action)
}

extension Coordinatable {
    nonisolated var id: ObjectIdentifier { ObjectIdentifier(self) }
}
