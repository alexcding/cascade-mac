import Foundation

/// Settings → Remote → Prevent this Mac from sleeping: held only while other Macs may connect, since a
/// Mac asleep answers no paired device. It stops the sleep that comes from being left alone, on battery
/// too; the display still turns off, unless the person asks for it to stay on too, which also keeps the
/// Mac from locking by itself, and a closed lid or Sleep in the Apple menu still puts it to sleep.
/// Quitting the app lets go of it.
@MainActor final class RemoteKeepAwake {
    static let key = "remoteKeepsMacAwake", screenKey = "remoteKeepsScreenOn"
    /// What `pmset -g assertions` shows beside the app's name.
    static let reason = "Cascade is reachable from paired devices"

    private let defaults: UserDefaults
    private var activity: (any NSObjectProtocol)?, screen: (any NSObjectProtocol)?

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    var isHeld: Bool { activity != nil }
    var holdsScreen: Bool { screen != nil }

    /// Told of each status read and each change of the setting.
    func follow(_ status: RemoteStatus?) {
        let wanted = status?.enabled == true && defaults.bool(forKey: Self.key)
        hold(&activity, wanted, .idleSystemSleepDisabled)
        hold(&screen, wanted && defaults.bool(forKey: Self.screenKey), .idleDisplaySleepDisabled)
    }
    private func hold(_ held: inout (any NSObjectProtocol)?, _ wanted: Bool, _ options: ProcessInfo.ActivityOptions) {
        if wanted, held == nil {
            held = ProcessInfo.processInfo.beginActivity(options: options, reason: Self.reason)
        } else if !wanted, let ended = held {
            ProcessInfo.processInfo.endActivity(ended)
            held = nil
        }
    }

    isolated deinit { follow(nil) }
}
