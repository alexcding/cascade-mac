import Foundation
import Security

/// Whether this build may use iCloud. Only one signed with a provisioning profile is: an ad-hoc or
/// plain development build carries no iCloud entitlement, and `CKContainer` would trap in it.
enum RemoteCloud {
    static let container: String? = {
        guard let task = SecTaskCreateFromSelf(nil),
              let value = SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-container-identifiers" as CFString, nil) else { return nil }
        return (value as? [String])?.first
    }()

    /// Connect from anywhere, on until it is turned off.
    static let setting = "remoteAnywhere"
    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: setting) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: setting) }
    }
}
