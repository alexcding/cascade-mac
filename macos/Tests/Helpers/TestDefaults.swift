import Foundation
import os

/// The preferences stores tests make, taken away again when the run ends.
///
/// A `UserDefaults(suiteName:)` store is a file in `~/Library/Preferences`, and `removePersistentDomain`
/// empties it without deleting it: every test left a file there at each run, over 100,000 of them by the
/// time it was noticed, and each app and disk scan that lists that folder pays for it. So a test makes its
/// store here. As the test process exits each one's file is deleted without being emptied first:
/// emptying it is one more change for the preferences daemon to write out, and that can bring the file back.
/// One that comes back all the same, or that a run that crashed left, goes at the end of a later run.
enum TestDefaults {
    static let prefix = "com.alexcding.cascade.tests."
    /// Longer than any run, so a sweep never takes a store from under another run going at the same time.
    static let staleAfter: TimeInterval = 3600

    /// An empty store of the test's own.
    static func store(_ label: String) -> UserDefaults { UserDefaults(suiteName: name(label))! }

    /// The name of an empty store, for a test that opens it again as a relaunch would.
    static func name(_ label: String) -> String {
        _ = cleanupAtExit
        let name = prefix + label + "-" + UUID().uuidString
        named.withLock { $0.append(name) }
        return name
    }

    private static let named = OSAllocatedUnfairLock<[String]>(initialState: [])
    private static let cleanupAtExit: Void = { atexit { TestDefaults.removeAll() } }()

    private static func removeAll() {
        let files = FileManager.default
        let folder = files.homeDirectoryForCurrentUser.appending(path: "Library/Preferences")
        for name in named.withLock({ $0 }) {
            CFPreferencesAppSynchronize(name as CFString)
            try? files.removeItem(at: folder.appending(path: name + ".plist"))
        }
        let cutoff = Date().addingTimeInterval(-staleAfter)
        for file in (try? files.contentsOfDirectory(atPath: folder.path)) ?? [] where file.hasPrefix(prefix) && file.hasSuffix(".plist") {
            let path = folder.appending(path: file).path
            if let modified = (try? files.attributesOfItem(atPath: path))?[.modificationDate] as? Date, modified < cutoff {
                try? files.removeItem(atPath: path)
            }
        }
    }
}
