import Foundation

/// Settings → Remote → Prevent this Mac from sleeping: held only while other Macs may connect, since a
/// Mac asleep answers no paired device. It stops the sleep that comes from being left alone, on battery
/// too; the display still turns off, and a closed lid or Sleep in the Apple menu still puts it to sleep.
/// Quitting the app lets go of it.
@MainActor final class RemoteKeepAwake {
    static let key = "remoteKeepsMacAwake"
    /// What `pmset -g assertions` shows beside the app's name.
    static let reason = "Cascade is reachable from paired devices"

    private let defaults: UserDefaults
    private var activity: (any NSObjectProtocol)?

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    var isHeld: Bool { activity != nil }

    /// Told of each status read and each change of the setting.
    func follow(_ status: RemoteStatus?) {
        let wanted = status?.enabled == true && defaults.bool(forKey: Self.key)
        if wanted, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(options: .idleSystemSleepDisabled, reason: Self.reason)
        } else if !wanted, let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
    }

    isolated deinit { follow(nil) }
}
