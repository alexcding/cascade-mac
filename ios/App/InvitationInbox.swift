import CloudKit
import SwiftUI

/// The invitation link the person opened, until the app has shown it.
@Observable @MainActor
final class InvitationInbox {
    static let shared = InvitationInbox()
    var link: CKShare.Metadata?
}

/// iCloud hands an opened invitation to the scene's delegate, which SwiftUI has no modifier for.
final class SceneDelegate: NSObject, UIWindowSceneDelegate {
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        if let link = options.cloudKitShareMetadata { InvitationInbox.shared.link = link }
    }

    func windowScene(_ windowScene: UIWindowScene, userDidAcceptCloudKitShareWith metadata: CKShare.Metadata) {
        InvitationInbox.shared.link = metadata
    }
}
