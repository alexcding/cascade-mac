import Foundation
import Security

/// Whether this build may use iCloud. Only one signed with a provisioning profile is: an ad-hoc or
/// plain development build carries no iCloud entitlement, and `CKContainer` would trap in it.
enum RemoteCloud {
    static let container: String? = granted("com.apple.developer.icloud-container-identifiers").first

    /// Whether this build may make an invitation's one-time link, an entitlement of its own:
    /// `CKShare` traps without it (docs/remote/08-anywhere.md, "Signing").
    static let invites = granted("com.apple.developer.icloud-extended-share-access").contains("InProcessOneTimeLinks")

    private static func granted(_ entitlement: String) -> [String] {
        guard let task = SecTaskCreateFromSelf(nil) else { return [] }
        return SecTaskCopyValueForEntitlement(task, entitlement as CFString, nil) as? [String] ?? []
    }

    /// Connect from anywhere, on until it is turned off.
    static let setting = "remoteAnywhere"
    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: setting) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: setting) }
    }
}
